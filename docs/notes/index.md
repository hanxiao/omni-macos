# Index, store, crawl and search engine

Moved out of CLAUDE.md on 2026-10-03, section text unchanged except where marked SUPERSEDED or
UPDATED. Dated findings, measurements and rejected options: read the section before touching
the code it names.

## Content sharing: one content, one vector (docs/schema-v5.md)

IT IS THE LAYOUT, NOT A SETTING. `OMNI_CONTENT_SHARING`, `OMNI_CHUNK_SPLIT` and
`OMNI_SPLIT_CUTOVER` were the arms while it was being built and all three are DELETED - a v5 index
has no unshared mode to fall back to, and a flag that nothing can turn off is a flag that lies
about what it controls. The A/B lives in git history and in the numbers below. Two files holding
the same passage cost one vector and one position in `.vecs`, and both still answer for it. The full design, every measurement and every rejected option are in docs/schema-v5.md; what
follows is what a reader needs before touching this code.

- A ROW AND A POSITION ARE DIFFERENT NUMBERS NOW, and they were the same number for four years.
  Every place that indexed a per-CONTENT array with a ROW index was silently wrong and compiled
  fine: the rerank's `out[ROW]`, the dead-row mask over the delta scores, the hole recorder, the
  coverage audit, the restore's rank pairing. If you touch anything that reads `deadRows`,
  `occSlot`, `coveredRows` or `flat16`, decide which unit you are in first.
- WHAT IT BUYS: 38.5% of text chunks on the real 2.68M-file index are duplicates (5.4 GB of a
  15.4 GB vector file); 9.3% on one project's agent logs. The rate is a property of the corpus.
- WHAT IT DOES NOT BUY BY ITSELF: GPU time. Duplicates inside one pass were ALREADY collapsed by
  the indexer's own key cache, in every build, so a one-pass benchmark reports the same
  `tokensProcessed` whatever the store does. `VectorStore.vectorsForContentKeys` adds the part that
  falls OUTSIDE a pass - content indexed today meeting the encoder again in a file crawled next
  week - and it is worth 0.6% across two different projects' agent logs, because those corpora
  barely overlap. The case for it is that the window is right, not that the number is big.
  `OMNI_STORE_REUSE=0` turns it off. TEST IT ON FILES THAT DIFFER: two identical files never reach
  the encoder twice anyway (file-level dedup, 0.4.9), so a duplicate-file fixture reports zero
  embeddings whether or not chunk reuse exists.
- WHAT IT COSTS: the store's write path is 11-16% slower in isolation and that is invisible end to
  end (122.4/123.2s with against 123.4/122.8s without on the same corpus), because indexing is 99%
  GPU. Search costs nothing measurable at 9,729,693 chunks: p50 4.3ms in both arms.
- SAME ANSWERS. `omni-verify searchreal <model> <index>` digests the top-10 paths, scores and kinds
  of ten queries across four scopes - plain, kind:text, kind:image and a folder prefix, which take
  different routes through the reducer - and the digest is identical in both arms on the real index
  (134b9ff183fd2f29). It must be: the occurrence mirror is the identity on an index whose contents
  are not shared, so a digest that moves is a read-path bug, not a ranking opinion.
- THE UPGRADE is `chunks.slot`, filled in from the RESIDENT state a slice at a time (200k rows,
  ~0.25s each; 12.2s in total on the real index) with a chunk-id watermark. Coverage refuses to
  advance until it is complete. The watermark is turned back into a row index by a SCAN, never a
  bisection: hole rows carry no chunk id, so a bisection over a column with 254,000 zeros in it
  lands wherever the zeros put it.
- `omni-verify sharebench <model> <root>` is the end-to-end A/B: chunks, vectors, tok, and search
  latency for one arm, run it twice with the env var flipped.

## 717 "failed" files, and both reasons were the same lock (2026-09-20)

Found by watching the status line during a real migration, not by a test: `717 failed`. Every one
of them was `SQLITE_BUSY`, and no file had anything wrong with it.

- THE MAIN WRITE PATH OPENED A DEFERRED TRANSACTION. `beginTxnLocked` was `exec("BEGIN;")`, which
  takes no lock, so the first statement that writes has to UPGRADE - and SQLite returns
  SQLITE_BUSY *immediately* there rather than calling the busy handler, because the connection
  already holds a read snapshot and waiting could deadlock. So `PRAGMA busy_timeout=5000` never
  applied to the write path at all. Measured, and it is not subtle: with `BEGIN;` a contended
  write gives up in 0.13 MILLISECONDS; with `BEGIN IMMEDIATE;` it waits the full five seconds.
  Every other write transaction in VectorStore already used IMMEDIATE; the main one predated the
  idiom. `StoreBusyTests` asserts the elapsed time, which is the one signal that separates them.
- THE ERROR THREW AWAY THE REASON. `upsertFileLocked` returned nil and the caller raised
  "store: file id failed" - so a lock, a constraint and a full disk were indistinguishable in the
  log. Worse, the DIRECTORY insert's return code was not checked at all: a BUSY there left the
  `dirs` row unwritten, the SELECT after it found nothing, and the failure surfaced as
  "no dir id" with `sqlite3_errmsg` saying "not an error" - because the SELECT had succeeded in
  finding no rows. The codes are carried now (`insRC=5 selRC=101` is what cracked it).
- A LOCK IS NOT A FAILED FILE. `OmniError.storeBusy` is its own case and
  `Indexer.writeWaitingOutLocks` waits it out with backoff past the longest maintenance
  transaction there is (the split build's ~150 s), because the vectors have ALREADY been computed
  - failing threw a batch of GPU work away AND told the user their files had failed. The sleeping
  happens on the indexing thread, never inside the store's serial queue, where it would block
  searches. Any other store error still fails the file at once.

    same clone, same migration, 15-18 min of a live pass
    before                 717 failed
    BEGIN IMMEDIATE        14 failed
    + wait out the lock    0 failed, 23 locks waited out

## Reading an index WHILE it migrates (omni-verify migprobe, 2026-09-20)

"Does the app still work during the migration" was only ever answered by a UI suite asserting the
window was still there. That is SURVIVAL, not correctness: a read path that returns the wrong ten
files, or an empty browse listing, keeps the window up and passes. `omni-verify migprobe <model>
<index>` asks the other question - it takes every answer BEFORE the migration starts, drives the
migration on a background thread, and keeps asking the identical questions while it runs.

- THREE READ PATHS, because they fail differently and only one is a search: search over four
  scopes (plain, two kind filters, a folder prefix - different routes through the reducer and the
  mask); FIND SIMILAR, which pools a file's stored vectors BY ROW and is the path that went silent
  when positions and rows diverged; and BROWSE, which is SQL on its own read-only connection and
  is the one that notices the row table being swapped underneath it.
- MEASURED on the real 9,773,836-chunk index: 1,979 rounds of 51 answers over 1,424 s, spanning
  the cutover in both directions (`phases ["split=false", "split=true"]`), ZERO mismatches.
  Latency per operation, idle against during: search p50 5.3 -> 5.7 ms (p95 5.9 -> 7.2, max 5.9 ->
  76.5), find similar 4.9 -> 5.0 (max 176.6), browse 67.2 -> 76.0 (max 288.5). Busline `wasted` 0
  and `peakDepth` 1 on both lanes, so nothing queued up. The maxima are a query landing behind a
  slice or the publish transaction; they are one-time and bounded.
- IT REFUSES TO PASS VACUOUSLY, and that guard earned its place twice in one afternoon. First run:
  3 rounds, 2 s, "every answer identical" - the migration thread had given up immediately because
  `runMigrationStampsForTest` stops after a few stamps make no progress and a stamp makes no
  progress while a query is in flight. Second run: 435 rounds, 515 s, phases `["split=false"]` -
  the active window closed before the cutover. Both compared one layout against itself. The probe
  now fails unless it observed BOTH sides.
- THE PROBE NEEDS THINK TIME or it is a denial of service rather than a test: with no pause the
  slot backfill reached 2.4M of 9.77M rows in 20 MINUTES. 250 ms between rounds is still an order
  of magnitude more aggressive than a person typing.

THE YIELD BOUND WAS THE DEFECT THAT FOUND, and it is a real one. `maxYieldToSearch` is not just
"how long until maintenance gets a turn", it is the whole DUTY CYCLE under sustained load: breaking
through buys exactly ONE stamp, which does one 200k-row slice and re-arms, so the next call finds
the clock reset and yields again. At 120 s that is one slice every two minutes - about 100k rows a
minute against the 12.2 SECONDS the same backfill takes on an idle store, so a user who keeps
searching (or an agent polling the HTTP endpoint, which is the case the bound was added for) waits
HOURS for a migration that is minutes of work. Lowered to 20 s, `OMNI_YIELD_BOUND` A/Bs it:

    yield bound   slot backfill under continuous querying      whole migration
    120 s         2.4M of 9,773,836 rows in 20 min             never finished in 41 min
     20 s         5.4M in 10 min                               1,348 s, complete

The worst a query can wait behind maintenance is UNCHANGED by this - a slice is still ~0.25 s -
only its frequency moves, from 0.2% of wall clock to 1.2%, against the 20% the same code spends
when the app is idle. In steady state it costs nothing: with the migration done the stamp finds no
work, so the break-through is a no-op that happens six times more often.

## Run the app, not just the tests (2026-09-17)

A whole content-sharing suite passed while the APP stored one vector per chunk. Every test drove
the store directly, one or a few files at a time; the app writes many files per `replaceMany`, and
that shape had no coverage. Reading the slots back out of an app-built index found it in a minute:
one content key, six files, six different slots.

- THE CHECK THAT FOUND IT: index a scratch corpus with the real app, then
  `sqlite3 <db> "SELECT COUNT(DISTINCT slot) FROM chunks WHERE slot>=0"` against
  `SELECT COUNT(DISTINCT chunk_key) FROM chunk_text WHERE length(chunk_key)>0`. They must be EQUAL.
- ISOLATE WITH `-omni.addedFolders`, NOT `-omni.roots`. Roots is a legacy fallback that `loadRoots`
  reads only when addedFolders is ABSENT, and an argument-domain override does not remove a
  user-domain key. All five UI suites had it wrong and were crawling the tester's real folders.
  `-omni.dbDir` does isolate, which is why nothing was damaged.
- XCUITEST WOULD NOT START HERE: "Timed out while enabling automation mode", three times, after
  clearing stale runners and waking the display. Driving the built app with `open -n --args` plus
  `cliclick` and `screencapture` worked and is enough to verify a pipeline end to end.

## Content-defined chunking (OmniKit/ContentChunker.swift)

ON by default; `OMNI_CDC=0` is the escape hatch. The fixed grid cut at `i * step`, so an inserted
line moved every boundary below it; boundaries now come from the bytes around them.

- THE MIGRATION COSTS NOTHING. "Unchanged" is mtime and size, so turning it on re-indexes nothing:
  a file keeps its generation-1 chunks until it is edited. The key spaces are disjoint
  (`ChunkKey.grid` vs `ChunkKey.text`), so one index holds both safely. `ChunkGenerationTests`
  pins it.
- MEASURED EDIT COST, through the real indexer on an 11-chunk file: a one-line insertion at the top
  re-embeds 11 chunks under the grid, 3 under this cutter.
- MEASURED CORPUS COST, same run, agent logs: 9,686,235 tokens -> 5,037,368, 20,731 vectors ->
  10,546, 122.0s -> 65.0s. Source tree: 2.08M -> 1.62M tokens, 4,976 -> 3,833 vectors, 31.1 ->
  24.6s. Half the vectors because content-defined boundaries make the same passage in two files
  into the SAME chunk; the grid only manages that when the files happen to be aligned.
- RETRIEVAL IS UNCHANGED, and it had to be measured: the grid's 200-character OVERLAP is itself the
  mitigation for a query straddling a boundary, and this cutter has none. `omni-verify cutgate
  <model> <root> [queries] [window]` indexes one corpus twice in one process and scores the same
  queries against both arms PAIRED - comparing two recall rates at 2000 queries cannot see a
  difference below ~0.023 and the differences here are 10x smaller. Six comparisons, z between
  -0.98 and -0.10, signs mixed. RUN THE 120-CHARACTER WINDOW: shorter than the grid's overlap is
  the adversarial case, and it is the one that came out slightly positive.
- SIZES COUNT CHARACTERS, NOT BYTES. The hash sees bytes; the gates count scalars. In bytes, a
  Chinese document at an 1800-byte target holds 600 characters against English's 1800 - a third of
  the context per chunk on the corpora least able to spare it.
- THE SIZE SETTING STILL WORKS. `Params.forMaxChars` derives the floor and ceiling from Settings >
  Performance > "Characters per chunk", and the fingerprint carries all of them, so changing the
  setting re-cuts rather than mixing two cut sizes into one key space. The label lost the word
  "Max" with this change: the setting is now the TARGET a chunk lands near, and the hard ceiling is
  a little over twice it.

## Emptying a Photos library left its rows immortal (fixed 2026-09-12)

The ghost rows behind the missing thumbnails were not a Photos bug and not iCloud - they were a
RECONCILE bug, and the mechanism is worth knowing because it guards deletions.

The stale sweep protects a root that crawled empty: "a root that yielded zero files is almost
certainly unreadable (permission revoked, volume offline), not emptied". For a FOLDER that is
sound - the filesystem gives no other signal. For a Photos source it is wrong:
`PhotoLibrary.enumerate` returns ok/not-ok explicitly, and the code was already throwing that
signal away, leaving the total at 0 in BOTH cases. So a library the user emptied looked exactly
like one we had lost access to, and its rows were never swept - which is why 12 assets that no
longer exist still had index rows, and why their thumbnails fell back to type icons.

`Indexer.blindRoots(totals:photoRoots:unreadablePhotos:)` is now a named static with
`BlindRootTests` covering all four cases, because it decides what gets DELETED and does not belong
in a closure. A folder root keeps today's behaviour exactly; a Photos source is blind only when
`enumerate` actually failed. The ghosts clear on the next pass that includes the Photos source -
both `index(roots:photos:)` call sites pass it, and `rootOf` already resolves `photos://all/...`
to its root, so the sweep reaches them.

## Several folders at once (issue #18, 2026-09-13)

"Parent consumes child": with one indexed root you could scope a search to that root or to a single
folder under it, never to two siblings - and adding the children as SOURCES does not help, because
an indexed parent already covers them. The scope was a single `String?` and `case "in"` was
last-one-wins, so `in:A in:B` silently became `in:B`.

`SearchFilter.folderPrefixes: [String]` now holds them all, with `folderPrefix` kept as a
single-folder accessor - most callers scope to one, and `filter.folderPrefix = path` reads better
there than a one-element array. `underAnyFolder` keeps the ONE-folder case at exactly one
allocation-free byte compare and only loops when there are several: it runs once per FILE while the
path table is rebuilt, 2.6M times on this index, which is why the boundary bytes are precomputed.

THREE THINGS THAT WOULD HAVE BITTEN LATER:
- THE PATH-ALLOW CACHE KEY MUST CARRY EVERY PREFIX. With only the first, the mask built for `in:A`
  is served to a later `in:A in:B` and B's files vanish from the results - a bug that can only
  appear once a second folder is scoped, i.e. only in the feature being added.
- THE DENSE-HIT FILTER USED BARE `hasPrefix`, so a SIBLING whose name merely starts the same way
  ("~/Docs2" under a "~/Docs" scope) was accepted. Everything else used the boundary form; this
  path was the odd one out. Fixed, and pinned by `testANamePrefixIsNotAFolderPrefix`.
- `filterFolders` RE-RUNS THE SEARCH IN ITS didSet, so the parser stages folders in a local and
  assigns once. Appending per qualifier fires a search per `in:`, each scoped to fewer folders than
  the user asked for.

BROWSING STILL TAKES EXACTLY ONE. `showsFolderBrowser` requires `filterFolders.count == 1`: the
empty-result region holds one listing, and showing the first of two would misrepresent the scope.
With several scoped the idle prompt says "Search N folders" and the chips show each, individually
removable (chip removal already rebuilds the query from the survivors).

`enterFolder` REPLACES the scope (browsing means "I am looking at this folder now");
`addFolderToScope` adds, and is what the context menu's "Add to Search Scope" calls - one item in
`FolderMenuItems`, so it appears in the sidebar and the browser alike. Adding a folder already
covered by the scope is a no-op, and adding a parent drops the children it now covers.

SERVING TAKES `folders: [...]` alongside `folder`, merged, so existing callers are unaffected. The
MCP tool description says why adding sources instead does not work, because that is the trap the
reporter hit. Verified end to end over HTTP on a three-folder corpus: unscoped returns all three,
`folder` returns one, `folders` returns exactly the two named.

## Folder-scoped search: what it actually costs (measured 2026-09-12)

Folder scoping is a headline feature now, so the numbers are here rather than assumed. Real index,
2,661,412 files, Release build, `OMNI_PERF_LOG=1`.

DEPTH IS NOT A COST. The per-file test is `path.utf8.starts(with:)`, which bails at the first
differing byte, so a deep prefix is no dearer than a shallow one: 69.8 ms at
`~/Documents`, 62.7 ms at `~/Documents/jina-mcp`. Do not go looking for a depth problem.

The cost that IS real is the per-file allow table in `pathAllowGPULocked` - one O(live files) pass,
~65 ms, which is MORE than the rest of a warm search (40 ms). It is cached, keyed on
(folderPrefix, ext, tag terms, nGlobal).

THE BUG THAT WAS THERE: the cache was cleared by every row mutation, through
`invalidateTagFilterCacheLocked` -> `invalidatePathAllowCacheLocked`, which `fileChunkInc/Dec`
calls on every chunk written. So while the index was live, a folder-scoped search rebuilt the
whole 2.66M-entry table on essentially every keystroke. Measured before the fix: EIGHT rebuilds
for one folder, `files=` unchanged across all eight, 62 ms each.

THE FIX: a second cache slot for filters with no tag component, which row mutations do not clear.
A tag-free table is a pure function of (folderPrefix, ext, `idPath`), and `idPath` only ever
APPENDS - `internPath` is its single writer, a delete leaves the entry behind (a file id outlives
its rows), a rename interns a new id - and appends move `nGlobal`, which the key already carries.
So a chunk mutation cannot change it. A TAG filter keeps the old slot and the old invalidation,
because its resolved path sets genuinely do depend on row content. All three places that rebuild
`idPath` wholesale (the wipe, and the quant-replica adoption) call `resetPathAllowCachesLocked`.
After: 8 builds for 8 distinct searches, and a second keystroke on the same folder costs nothing.

OBSOLETE (re-measured 2026-10-03): since the path table answers folder tests per directory
(`filesUnder`), the build is 6.5 ms on the 2.68M-file bench index (`path-allow build=` in the
perf log), so a second cache slot is not worth its 10 MB. Original note:
STILL OPEN, deliberately not done: the tag-free slot holds ONE entry, so browsing A -> B -> A
rebuilds. A small LRU would fix it at ~10.6 MB per entry (2.66M floats), and making the build
itself fast would need a per-file dir id in memory so the test becomes an array lookup instead of
a UTF-8 compare - which means touching `idPath`, whose load order is contractual. Neither was
worth doing unasked; both are real options if folder browsing ever feels heavy.

## Apple Photos (OmniKit/PhotosSource.swift)
- Photos assets ride the file pipeline under `photos://<source>/<escaped localIdentifier>/<name>`
  paths. They are NOT filesystem paths: never build a file URL from one (CrawledFile.isPhoto).
- `PHImageRequestOptions.isSynchronous` IGNORES `deliveryMode` and behaves as
  `.highQualityFormat` - Apple documents this. Three requests here set it alongside a delivery mode
  chosen precisely to avoid that mode, so the #13 fix (`.opportunistic`, so an Optimize-Mac-Storage
  derivative is accepted) never took effect and #17 reported the same symptom on 0.7.4: only
  downloaded originals indexed. Requests are async with a semaphore now, and the decode asks
  `.highQualityFormat` first (a materialized asset is unchanged) then falls back to `.fastFormat`,
  which accepts the resident derivative. NOT reproducible on this machine - the library here has 12
  local assets - so it wants confirmation from the reporter.
- A photo with no local copy produces NO rows, NO error and NO log line, which is
  indistinguishable from one that was never considered - which is why #17 went two releases before
  anyone could say how many photos it was. `IndexProgress.photosNotLocal` counts both halves (the
  locality gate and a decode that returns nothing) and Storage shows it only when it is non-zero.
- HARDENED RUNTIME GATES TCC. The app is unsandboxed, but tccd still refuses to show the Photos
  prompt for a hardened binary that does not DECLARE
  `com.apple.security.personal-information.photos-library` (App/Omni.entitlements) - the request
  returns denied with nothing recorded, and the log line is "Prompting policy for hardened
  runtime; service: kTCCServicePhotos requires entitlement ... but it is missing".
- A request made while ANOTHER TCC prompt is on screen also returns denied without asking; trust
  `authorizationStatus`, not the reply.

## Resident memory is v5-shaped too (2026-09-22)

v5 normalised the DATABASE (dirs -> files -> occurrence -> chunk); memory stayed one flat
occurrence-shaped table until this. Measured on a live 2,738,897-file / 10,702,966-occurrence index
with `footprint`/`vmmap`/`heap` (7.6 GB): a 96-byte `Row` per occurrence carrying the path, the kind
as a String and five per-FILE facts (1,027 MB); 2,742,399 path Strings (549 MB for 393 MB of text);
three collections over those Strings; and 465 MB of `MALLOC_LARGE (empty)`.

- THE SETTINGS PANEL NAMES EVERY TABLE (`VectorStore.SearchMemory`, grouped by what sets the size:
  occurrence, file, content). It used to report two numbers, and because `Model` is computed as
  MLX's active total MINUS what the store reports, every unnamed index array was billed to the model
  weights (628 MB of `bitBase` on that index). Add a resident table, add it there.
- A ROW IS 24 BYTES OF IDS (`fid`, `ci`, `slot`, `kc`, `chunkID`), `_isPOD`. Path, kind and the
  per-file facts are read through `filePaths`, `idKind` and `fileMeta` (`pathOf`/`kindOf`/`metaOf`,
  or `RowTables` where there is no store). `fileMeta` moves in lockstep with the path table at every
  site that writes it. Metadata is per file, last write wins; a tombstone writes only while no live
  row of its file has.
- THE PATH TABLE IS `PathTable`: directories once, names once, a directory id per file, a hash index.
  LOOKUP IS CANONICAL, NOT BYTES - `storedSpellingLocked` maps an NFC watcher path onto the NFD bytes
  an older build wrote, and a byte-keyed table would index that file twice. Entries are hashed with
  Swift's String hash and confirmed by bytes only when both sides are ASCII.
- FOLDER TESTS ARE PER DIRECTORY, AND EXACT: a folder's closing "/" must fall inside the directory
  part because a name has no "/". Two semantics exist and each call site keeps its own - BYTES for
  the search filter and folder delete, `String.hasPrefix` for counts and the folder map. The one
  case they differ per file (a name starting with a combining mark, directly in the folder) is
  judged on the full String. `PathTableTests` pins both against the original expressions on paths
  chosen to separate them.
- NEVER BUILD A PATH STRING PER ROW OR PER FILE IN A LOOP. `filePaths[i]` allocates. Loops use
  `filesUnder`, `acceptedFilesLocked`, the byte accessors, or collect file ids and convert once.
- `PaperVectors.path` IS "f<k>" - at most 8 characters, which Swift stores INSIDE the String struct.
  Every memory benchmark built on it measured path tables that cost zero bytes, which is how 549 MB
  stayed invisible. Use `omni-verify storemem --real-paths` / `pathbench`, never the paper corpus,
  for anything about memory.
- TWO CRASHES THIS FOUND, both per-row GPU arrays sized by CONTENT count and used at OCCURRENCE
  count: a `type:` filter on a full-mode index with shared content, and a date filter on every
  quantized tier (the 1-bit tier of a large index included). Both were MLX shape errors, i.e.
  fatalError. `FilteredSharedSearchTests`; `reducecheck` with `OMNI_GPU_REDUCE=1` must complete.
- `malloc_zone_pressure_relief` runs after one-shot phases (open, compaction, vacuum, split build,
  v4 drop) - never per query. It returns free pages only, so it cannot change an answer.
- A FILTER ASKED LAZILY STAYS LAZY. The host reducer tests only files that could still enter the
  top K, and under a narrow folder filter the top K never fills - so its old `accepts(path: ...)`
  built a String for EVERY file on EVERY query (+130 ms at 2.7M files). `CompiledPathFilter` compiles
  the path clauses once per query and answers per file id from bytes. Precomputing a full [Bool]
  there would be the wrong fix: O(files) per query where the old code was nearly free on a broad
  filter. Full arrays (`acceptedFilesLocked`) are for callers that read every file anyway.
- MEASURED, `omni-verify pathbench 100000` on one shared store (`PATHBENCH_SRC`), before/after, two
  reps, every digest identical: path memory 26.3 -> 12.5 MB, footprint after open 62 -> 43 MB,
  `fileCounts`/`indexSummary` 51 -> 1.5 ms (the stats tick during indexing), a one-directory search
  53 -> 1.5 ms warm, listing 15 -> 12.5 ms, open 338 -> 332 ms. Build the store ONCE: its build is
  minutes at this size and is not what is measured; set OMNI_IDLE_FOLD=0 OMNI_VEC_COVERAGE=0 or idle
  maintenance scans stretch it further.
- `deleteExtensions` is set-based like `deleteUnderFolder` (temp.victims, one orphan recount):
  pathbench 100k, dropping 25k files, 1483 -> 479 ms, same digests (2026-09-23). The per-file
  loop paid a recount and ~10 statements per file.

## Folder map read rows as slots (fixed 2026-09-22)

`pooledFilesLocked` - the streaming pull every folder map uses - read `base + row * dim` from a
buffer indexed by CONTENT slot. Since v5 shares content, rows outnumber slots: every 0.13.x map
pooled other files' vectors, and on a large folder the read ran off the buffer (Visualize > UMAP
on a 66,762-file folder: EXC_BAD_ACCESS in `accumulateBF16`). Now `slotOf(i)`, like every other
reader. `FolderMapSharedContentTests` fails without the fix. All other `flat16` readers audited.

## Launch and the first search (2026-09-23, real 2.7M-file / 10.7M-row index, cold clones)
- A COLD CLONE IS A COLD START: `cp -c -R` gives new vnodes, so the page cache does not carry over.
  Timelines come from `OMNI_PERF_LOG=1` "launch ..." / "store ..." lines (now in bootstrap and the
  store open) and `OMNI_SEARCH_TIMING=1` (stdout is made unbuffered when it is set).
- 0.13.8 AS SHIPPED: ready 28 s, first search 3.5 s. Causes, each fixed:
  - NO ROW SIDECAR EVER EXISTED AT LAUNCH. Quit is `_exit(0)` without `close()`, and the idle stamp
    waits 90 s of no mutations, which a watched home folder never gives. Every launch scanned 10.7M
    rows out of SQLite (24 s cold). `quiesceForQuit` now stamps it, bounded at 5 s (measured 0.54-0.59 s).
  - `sweepDroppedImageTemps` listed $TMPDIR (50,793 entries) on the main thread in `AppModel.init`:
    2.3 s before bootstrap. Off-main now, deleting only entries older than the launch.
  - The adopt's row rebuild computed each file's extension through a new path String and NSString
    (plus a PathTable struct copy per access): 2.2 s. Aggregates are deferred to one pass after the
    loop (`settleAggregatesLocked`) and `PathTable.lowercasedExtension` reads the name bytes,
    deferring to NSString for anything but plain ASCII alphanumerics (0 mismatches on 2,739,258 real
    paths; `PathExtensionTests`, `testAdoptedAggregatesMatchTheScan`): 0.33 s.
  - The first search waited 2.9 s on the store queue behind `allIndexedPaths()` - a SQLite join over
    every file for the filename index rebuild. Built from the resident tables now; identical set
    (`OMNI_VERIFY_PATHS=1` compares).
  - The rest of the first search was faulting in the 10 GB vector file (877 ms vs 143 ms after a
    read-through). The launch now reads it as the bar's last stage (`prefetchVectorFile`, 1.6 s here)
    when it is at most a quarter of RAM, waiting at most `warmBudget` (4 s) and finishing in the
    background after that - bounded and skipped on small Macs, per the M2 lesson.
- RESULT, same cold clone with a sidecar: 0.13.8 ready ~9 s, first search 2.3 s; new ready 4.2-5.1 s
  including the read, first search 0.14-0.22 s. Remaining: path table decode 0.9 s (String hashing
  per path; progress is reported through it), row count 0.56 s, process start ~0.9 s.
- THE BAR: index share weighted by measured cost (read 10%, paths 63%, samples 4%, rows 23%); the
  vector read gets the last 20% only when it will run. `OMNI_PERF_LOG` logs every 10% crossing.
- RESULT CONTEXT MENUS ARE BUILT ON HOVER (`LazyContextMenu`): macOS builds `.contextMenu` eagerly
  per rendered row. Armed on first hover and never disarmed, and always armed for a selected row or
  with VoiceOver on. `PerfTourUITests.testRightClickShowsTheFullMenu` right-clicks an unhovered row in
  both views; it fails with the menus never armed. Per result arrival in the gallery on the real
  index: 347-410 ms of main thread on 0.13.8, 279-289 ms now.
- MEASURING TYPING ON THE REAL INDEX: totals swing with how many searches complete while the harness
  types (33-62 per run), so compare stall time over 150 ms PER ARRIVAL, and give the base clone a
  row sidecar first or the launch's scan lands inside the typing phase. A missing base index opens
  an empty one and every search returns 0 hits - `perf-tour.sh` now refuses to run without it.

## v5 write path: queries the partial slot index could not see (2026-09-23)

Measured on APFS clones of the real 6.55M-content / 10.7M-occurrence index, no schema change:
- EVERY FILE WRITE SCANNED `chunk` TWICE. `dropOrphanedContentsLocked` asked `IN (SELECT id FROM
  chunk WHERE refs = 0)`, which no index answers, on every `replaceMany`, new files included. Now it
  narrows the temp `split_aff` list by primary-key probes and deletes by it. Same rows changed.
  `[replaceMany] sql=` on the same batches: 1,084-1,922 ms (0.13.8) against 1.1-1.9 ms; 20 edits
  in 23 ms. After adds, edits and deletes: 0 orphaned contents, snippets or staged vectors, 0 wrong
  refs. That fix is what took `deleteExtensions` from 72 s to 1.5 s; set-based, it is now 0.48 s.
- THE PARTIAL INDEX `idx_chunk_slot_v5 ... WHERE slot >= 0` IS ONLY USED WHEN THE QUERY SAYS SO, and
  where it says so matters: `slot >= C AND slot < T` scans (0.21 s); `... AND slot >= 0` LAST uses
  the index (0.004 s); `slot >= 0 AND ...` FIRST makes 0 the range start (0.08 s). Applied to the
  coverage stamp, `MAX(slot)` (0.18 s -> 0.000 s) and the holes check, which is an EXISTS now
  (0.53 s -> 0.005 s).
- The open counts occurrences once; the row-cache check reuses it while `mutationGen` is unchanged.
- Not done, from the same review: PASSIVE routine checkpoints (needs a measurement under browse
  traffic), per-row path strings in the SQL fallback loader, and for the next migration only:
  `occurrence.locator` out of the hot table, dropping `chunk.refs`.

## Ignore defaults (2026-09-23)

- New default rules go in `OmniIgnore.addedDefaults` and ship by bumping `ignoreDefaultsVersion`
  in AppModel: an existing `.omniignore` gets only the missing lines, once, silently; a rule the
  user later deletes stays deleted. The excluded files are pruned at the next launch.
- Prune with `OmniIgnore.excludesIndexedFile()`, never `isIgnored(file, isDir: false)`: the latter
  skips every directory rule.
- An isolated run (`-omni.dbDir` launch argument) keeps its `.omniignore` beside its index and never
  writes the migration marker, so tests cannot migrate the user's real policy.
- NOT DONE (Han, 2026-10-25): default rules for agents' session stores (`.openclaw/agents/*/sessions`,
  `.claude/projects`, `.codex/sessions`, ...), proposed after agents' searches returned other agents'
  transcripts (half the top-5 slots in 157 searches). Han did not want them shipped to every user.

## Renamed folders, folder .omniignore files, OCR path check (issue #23, 2026-09-25)

Measured on an isolated run: renaming an added folder in the Finder is followed and re-embeds
nothing (`update ... dedup=112 tokens=0` for 112 files).

- A RENAME ONLY AVOIDS THE GPU WHILE THE OLD ROWS EXIST. Nothing renames rows (the path table only
  appends); the new path is indexed and content dedup copies the old rows' vectors. So every change
  here is about ORDER: the old rows must outlive the indexing of the new path.
- VANISHED WATCHER PATHS ARE NOT HELD BACK. A rename inside a root already arrives as one watcher
  batch and reuses its vectors, even with 60 images landing during it (measured, dedup = file
  count). A 5 s hold was tried: it only kept deleted files searchable longer.
- A CANCELLED `update()` DELETES NOTHING THAT VANISHED. It used to run the deletes after a cancel
  cut the embedding short; the app re-queues a cancelled batch, vanished paths included (they are
  kept even outside every root, since their only work is deleting rows).
- A RENAMED OR MOVED ROOT IS FOLLOWED (`followMovedFolders`): one bookmark per added folder
  (`omni.folderBookmarks`), resolved when a folder goes missing - on the watcher's vanished event,
  at launch and when the app becomes active. Trash and unmounted volumes are not followed. The new
  and old paths go to the reconcile as ONE batch, which indexes the new path first and deletes the
  old after; a catch-up pass plus a queued delete cannot hold that order at launch.
- A `.omniignore` INSIDE A FOLDER is rewritten into central rules anchored there
  (`OmniIgnore.scoped`, git's nested semantics, the folder path glob-escaped) and appended after the
  central file, so everything that reads `ignore` honours it with no second code path. Found by the
  crawl (`FileCrawler.onPolicyFile`, a name compare on entries it lists anyway) and by watcher
  events; remembered in `omni.folderPolicies`. The full pass never removes what a new rule
  excludes, so a change prunes under that folder explicitly - after the pass stops if one is running.
- THE OCR PATH CHECK JUDGES THE FILE, NOT THE SPELLING: `pathIsInIndexedRoot` resolves with
  realpath(3), so a path differing from the stored root in case or `/private` is accepted and a
  symlink out of a root is still refused.

## Recents (2026-09-25)

- The sidebar's first row, always present, Finder's `clock` symbol. It lists the 100 files with the
  newest `indexed_at` across every source (`VectorStore.recentlyIndexed`), on the browse connection.
- `indexed_at` has no index: one pass over `files` with a top-N sort, 0.27 s warm on the 2.68M-file
  bench index. A tie-break on `id` in the SQL cost 0.17 s more, so ties are broken in Swift.
- A delete removes the `files` row, so the newest stamps are live files; a widening window for
  contentless rows was built and dropped, since the store refuses to write one.
- It refreshes after every reconcile (`reloadBrowserIfTouched`) and, while a pass runs, every 20x
  the last query's time (floor 2 s), only while it is on screen.
- RECENTS IS A SCOPE, `in:Recents`, the way a browsed folder is `in:<path>`: `filterRecents` is
  what clicking it sets and what puts the listing on screen with no query. The store resolves
  `SearchFilter.recentsLimit` into the same allow set tag terms use (`resolveTagFilterLocked`), so
  every search route honours it, and caches it with them, cleared on any row mutation. It is read
  on the store's own connection (`recentPathsLocked`): `onReader`'s fallback is `queue.sync`,
  which deadlocks from inside the queue. A saved `in:Recents` search replays against what is recent
  then. Combined with `in:<folder>` it is the intersection.
- PerfScript `edit:<text>` is what the search field does with typed text (chips stay); `type:`
  and `search:` rebuild the whole box, so they drop a scope a click put there.

## Clipboard history (2026-09-29, docs/clipboard.md)

Opt-in. Each accepted clipboard change is a `.txt` or `.png` in `Application Support/Omni/Clipboard`
(beside the index under `-omni.dbDir`), and that folder is crawled like any root: no schema change.
The design, the rules and the four things building it found are in docs/clipboard.md; the ones that
bite are here.

- `roots` IS THE USER'S FOLDERS, `crawlRoots` ADDS THE CLIPBOARD. Anything that indexes or watches
  reads `crawlRoots`; anything a user sees as "my folders", and the served root check, reads `roots`.
- EVERY COPY OMNI MAKES GOES THROUGH `OmniPasteboard.copy`. A bare `NSPasteboard.general.setString`
  puts Omni's own output (a path, a transcript, the serving token) into the user's clipboard history.
- IGNORE RULES STOP AT THE ROOT. `isIgnoredIncludingAncestors(root:)`, `excludesIndexedFile(roots:)`:
  without the bound, the default `Library/` rule deleted watcher events under any root in
  `~/Library` (iCloud Drive, the clipboard).
- A QUERY MADE FROM THE CLIPBOARD IS NEVER ANSWERED BY ITS OWN CLIP (`clipboardSelfPath`).
- CHAOS RUNS USE A COPY OF THE APP: `Scripts/chaos-app.sh <dest.app>` re-bundles the build as
  `io.hanxiao.omni.chaos`, and `OMNI_CHAOS_APP=<dest.app> Scripts/chaos-run.sh ...` launches it by
  path and quits only it. By the real bundle id, `XCUIApplication.launch()` terminates whatever Omni
  the user has running, and chaos-run.sh used to `pkill -x Omni` besides.
- SERVING PORT FOR TESTS IS 51399, NOT 51299: 51299 is a port a real install here listens on, and an
  isolated run silently failed to bind while `curl` answered from the user's own index.

## The policy file is the only exclusion rule (issue #24, 2026-10-02)

- `.omniignore` DECIDES WHAT IS SKIPPED, and nothing in the code adds to it. Hidden names were a check
  in the crawl, the watcher and the legacy enumerator (`.skipsHiddenFiles`) that ran BEFORE the
  policy, so no `!` line could re-include a dotted folder and a `.omniignore` inside one was never
  read. They are now the `.*` line of the file: the default file has it as its first rule, and
  migration 3 (`withHiddenRule`) inserts it above the first rule of an existing file, so every line
  the user wrote comes after it and wins. Deleting it indexes hidden files; `!.obsidian/` re-includes
  one folder. A crawl with no policy file (tests, benchmarks, omni-verify) uses `.hiddenOnly`.
- WHAT STAYS IN CODE IS SAFETY, NOT PREFERENCE: Omni's own data (indexing the index feeds on itself),
  symlinked files and other volumes mounted inside a root, and packages (macOS decides what is one by
  registered type, which a name pattern cannot say). Type toggles and size caps are settings.
- THE GRAMMAR IS gitignore(5) IN FULL (`GitignoreGrammarTests`): trailing spaces dropped unless
  escaped, leading spaces kept, `\` escapes, `[...]` with ranges, `!`/`^` and POSIX classes,
  `**/x`, `a/**/b`, and `a/**` matching what is INSIDE `a` and not `a` itself (so `a/**` +
  `!a/keep.md` works). A pattern with a slash is relative to EACH indexed folder (it was matched from
  `/` and silently never matched) and still matches as an absolute path. The bases are recompiled in
  `restartWatcher`, which every change of crawled folders passes through. Migration 3 prunes once,
  since a relative line may match now. Migration steps run per version (`version < 2`, `< 3`):
  re-running step 2 would restore defaults the user deleted.
- Verified in the app on an old-style policy (`!.obsidian/`, `sub/readme.md`, no `.*`): the line was
  inserted above both, `.obsidian` and a folder-level `!.config/` were crawled, `.git` and `.cache`
  were not, `sub/readme.md` was excluded, and a file written into `.obsidian` was indexed by the
  watcher. 677 tests pass; `HiddenFolderPolicyTests` failed 10 assertions against the old checks.
- A DOT INSIDE A NAME IS NOT HIDDEN: `github.com`, `v1.2`, `node.js` are plain folders.
- DEFAULTS ADDED IN MIGRATION 3 (`addedDefaultsV3`), each measured on the real 377k-file index for
  what it removes and checked for anything a person searches: `*.xcassets/` (7,189 files of icon
  renders), `_build/` (1,837; already a new-file default, never reached old files), `CMakeFiles/`,
  `wandb/`, and Chromium/Electron profile insides - `**/Default/Extensions/`,
  `**/Profile */Extensions/`, `Web Applications/` and LevelDB's `[0-9]x6.log` (12,198 files). 21,922
  files in all, 5.8% of that index; `.*` removes none (hidden names were never indexed). REJECTED on
  the same data: `*.log` (6,065 files, 430k chunks, includes agent runs people do search),
  `Extensions/` alone (a Swift codebase has 6,442 real files under one), `out/`, `runs/`, `bin/`,
  `tmp/` (too generic), lockfiles (their extensions are not indexed at all).
- THE MATCHER RUNS ON UNICODE SCALARS, NOT `Character`s. Splitting a path into grapheme clusters,
  rebuilding Strings and hashing them was most of a check. Paths and patterns are folded the same
  way: ASCII lowercased as bytes, anything else composed (NFC) then lowercased, so a decomposed name
  on disk equals the composed one typed in the policy (`testDecomposedNamesMatchComposedPatterns`).
  Plain-name rules sit in a hash table keyed by the hash of the name's scalars; the rest are tried
  last first and stop at the first match. `omni-verify`-free benchmark: `IgnoreBenchTests` with
  `OMNI_IGNORE_BENCH=<dir>` (policy.txt + paths.txt). On the real index's 427,440 paths, decisions
  identical, per path: crawl check 4.3 -> 1.5 us, watcher check (ancestors) 35 -> 13 us, prune check
  3.5 -> 1.5 us.
- NO INPUT CAN HANG IT (`IgnoreRobustnessTests`): two or more `**` are memoised (six against a
  60-deep path was exponential), `**/**` collapses, a `[` with no `]` after it is a literal without a
  rescan, a pattern over 4,096 scalars is no rule (PATH_MAX is 1,024), and 3,000 random patterns from
  glob and escape characters run through all three checks without a crash.
- THE WATCHER DEFERS TO A FULL PASS. Events that arrive while a pass runs are buffered and applied
  when it ends, and a policy change (a folder's `.omniignore` edited) restarts the pass. A save in a
  folder the pass has already crawled waits for the whole pass. The likeliest reading of "the
  watcher sometimes does not kick in"; not reproduced, and changing it means running a reconcile
  beside a pass on one Indexer.
  FIXED 2026-10-03 WITHOUT running the two side by side: once events have waited `fsWaitLimit`,
  the pass is paused (`cancel(.pause)` keeps its work), the events are reconciled, and the pass
  resumes. A resume skips unchanged files at ~3 us each (`omni-verify passbench`: 0.07 s at 20k
  files, 0.30 s at 100k), so the limit is 20x that cost with a 30 s floor - ~2.7 min at 2.7M files.
  Measured in the app on a 100k-file first pass, a file saved 45 s in: findable by name after
  34 s, against 218 s (the end of the pass) on shipped 0.14.5.

## Speed review, all paths (2026-10-02)

- A CORE PINNED BY A CHECK THAT COULD NOT SUCCEED. `shouldReclaimHolesLocked` walked every
  position and hashed every row against `deadRows` (an audit that the hole list is exact), THEN
  compared the hole count with the reclaim threshold. The caught-up coverage stamp asks it, and that
  stamp runs two seconds after every write, under the store queue. On the live index (15,877 holes,
  threshold 420,820) a watched folder taking steady writes kept a core at 100% for days and queued
  searches behind each stamp. Threshold first, and an audit that disagrees waits 10 minutes.
  `StampBenchTests` (OMNI_STAMP_BENCH=<clone>, OMNI_HOLE_RECLAIM=0.5 to sit below the threshold) on
  the migrated 10M-position bench index, back to back: 247-495 ms per stamp before, 0.1 ms after,
  same decision. `HoleReclaimTests.testFewHolesAreLeftAlone` asserts the audit does not run.
- A LIVE INDEX CANNOT BE CLONED FOR A BENCHMARK while the app writes it: the clone opened as
  "slot bookkeeping off by 278 rows" and was refused. Use /Volumes/han2tb/bench-index, and run
  `runMigrationStampsForTest` first (OMNI_STAMP_MIGRATE=1): unmigrated, a stamp is migration work.
  `swift test -c release` needs `mlx.metallib` and `default.metallib` copied into
  `.build/arm64-apple-macosx/release/OmniPackageTests.xctest/Contents/MacOS/` to open a store.
- MEASURED AND LEFT ALONE: search p50 4.2 / p90 5.3 / p99 6.2 ms over 9,729,693 chunks, digest
  134b9ff183fd2f29 (unchanged); text embedding 83,085 tok/s (the paper's 83,105); end-to-end
  indexing of a 78-file text corpus 82,558 tok/s, under 1% below the encoder, so indexing is
  encoder-bound and the host side has nothing to give.
- A RESULT SET COSTS 19% LESS MAIN THREAD (963 -> ~780 ms list, 1021 -> ~838 ms gallery, medians of
  15 searches, `score:1%` on the scratch corpus, Release, `OMNI_PERF_SCRIPT` main-cpu per step).
  The causes were writes that notify observers of state that did not change, found by logging the
  values a body reads each time it runs (all unchanged, body re-ran anyway):
  - THE BACK/FORWARD TRAIL WAS OBSERVED. Every search appends to `navBack` and calls
    `navForward.removeAll()`, which notifies even on an empty array, and `canGoBack` /
    `canGoForward` were computed from them - so the toolbar (the chevrons) and the WHOLE MENU BAR
    (Go > Back) rebuilt on every result set. The trail is `@ObservationIgnored` and the two Bools
    are stored, written when they flip. Over 32 searches: menu bar 39 -> 8 evaluations, toolbar
    37 -> 7; list 882 -> 752 ms on its own.
  - The toolbar lived in `ContentView.body`, which runs two or three times per search
    (`isResolving` alone), and every run rebuilt the platform toolbar items. It is the
    `SearchToolbar` modifier now (App/SearchToolbar.swift), the shape `OCRToolbar` already had.
  - `rawResults.isEmpty` in the toolbar and window conditions is the stored `hasResults`; the
    selection in result order (Share, its tooltip, the File menu) is the stored `selectionOrdered`,
    no longer a filter over `results` on every read; `applyParsedQuery` builds the filters in locals
    and assigns each once and only if it changed (a reset then a re-set wrote all ten twice).
  - The scroll-to-first-row Task on a new result set is GONE: `.id(resultsToken)` already gives a
    new result set a new scroll view, which starts at the top, so the Task was a second layout of
    every visible row (~30 ms, two interleaved A/B rounds). Verified by screenshot in both views:
    scrolled to the end, new query, opens at the best hit. It was also the next suspect for the
    rare lazy-stack hang below, so a chaos run without it is now evidence either way.
  MEASURED AND NOT DONE: stable search-field bindings (an `@Bindable` proxy instead of
  `Binding(get:set:)`) changed nothing - the field's cost (~170-210 ms, measured by removing
  `.searchable`) is showing the new text, which a keystroke pays too. The toolbar items still cost
  ~150-200 ms (removing every item: 755 -> 605) with NO body re-running and no observed property
  reaching them in Instruments' causes - it is AppKit re-laying out their hosting views inside the
  window layout. `.id(resultsToken)` is ~170 ms and stays, for the scroll-position bug it fixes.
  RE-MEASURED 2026-10-03 WITHOUT APP NAP (testing.md, "APP NAP"): the figures above were taken on a
  background instance whose main thread had been moved to efficiency cores, which multiplies every
  step 4-5x. Not napped, a `score:1%` search over 240 text files (120 hits) is ~129 ms of main
  thread, and removing every toolbar item takes ~22 ms of it. By group, only sort/view is visible
  (~10 ms); its segmented view picker re-measured itself on each toolbar layout, as the OCR one did,
  and is pinned to 2 x 38 pt now: 127-132 -> 120-123 ms, three interleaved rounds, same pixels
  within a point. `ResultGrouping` computed both paths' extensions for every PAIR of hits (14,000
  bridges for 120 hits per keystroke); once per hit now.
- REDRAW AUDIT (2026-10-02): each common state traced 8 s with Instruments' SwiftUI template while
  nothing visible changes (results list and gallery, folder browser, Recents, Clipboard, OCR,
  Settings): ZERO view-body updates in every one. The waste was in states that change NARROWLY:
  - AN ARROW PRESS COST ~280 ms OF MAIN THREAD, ~115 of it the menu bar rebuilt three times (it read
    `selection`, `selectedPaths` and the ordered list, one notification each) and ~30 the toolbar's
    Share holding the selected URLs. Both now read `menuSelection` (AppModel.MenuSelection: count,
    transcribable, taggable, enclosing folder), written only when it changes, and Share builds its
    items when clicked (`SelectionShare`). 278 -> 146 ms a press in the list; presses that stay on
    screen are 15-20 ms. What remains is SCROLLING the selection into view (100-370 ms a press past
    the fold): SwiftUI laying out the lazy stack under the glass toolbar. Measured and ruled out:
    the scroll animation (254 -> 219 ms, not worth a jumpy scroll) and the marquee's per-row frame
    reports (no difference).
  - WHILE INDEXING, `indexedFiles` moved on every 1.5 s stats tick and the toolbar, the whole menu
    bar and every sidebar row read it only to ask "is there an index" - the menu bar rebuilt 11
    times in 10 s. `hasIndexedFiles` is stored and written when it flips.
  - EVERY LIST UPDATE RE-RAN EVERY VISIBLE ROW: `ResultRow` and `ResultGridItem` take closures, which
    do not compare, so SwiftUI could never skip an unchanged row. They are Equatable on what they
    show and `.equatable()` at the call sites. Live refresh while indexing (300 matching files
    landing): 2,404 -> 1,374 view bodies in 10 s, ResultRow 894 -> 372.
  - The harness: a scratch `scen.sh` launches an isolated instance, drives it with OMNI_PERF_SCRIPT,
    attaches `xctrace record --template SwiftUI` for 8 s, and exports `swiftui-updates` (bodies by
    view) and `swiftui-causes` (which @Observable property invalidated what). The positive control
    is five typed edits: 840 bodies. PerfScript `share` calls what File > Share does.
  - NOT VERIFIED VISUALLY: the share picker's placement - the screen was locked when it was built.
    It anchors at the click for the toolbar button and under the toolbar for the menu item.
- RETIRED 2026-10-02 (the owner's call: settled A/B arms, dead code, tests that test nothing), each
  verified by grep to have no caller and by the gates below to change no output:
  - OMNI_QUANT_ROTATE (randomized Hadamard before affine quant, TurboQuant's free half): MEASURED
    WORSE on this data, 4.5M rows, coarse-only arm: recall@10 0.9425 -> 0.9275, top1 0.880 -> 0.850.
    Our L2-normalized embeddings are already Gaussian per 64-wide group (crest 2.60, excess kurtosis
    -0.12), so there is nothing to Gaussianize. `quantdist` went with it; `hadamardcheck` stays for
    the 1-bit tier, which does rotate.
  - OMNI_RERANK_BITS (an 8-bit exact tier instead of bf16): recall@10 0.9885 / top1 0.965 at 8 bits,
    0.978 at 6, 0.941 at 4 against bf16's 1.0 - halving the file costs 3.5% of first results. Only
    worth revisiting as a memory-cap mode on machines that cannot cache the bf16 tier.
  - OMNI_VISION_BF16_SDPA, OMNI_VISION_SDPA_FP32, OMNI_VIZ_SDPA_LOOP, OMNI_SELECT_MASK_CACHE,
    OMNI_VIZ_LAZY_PCA, OMNI_VIZ_CACHE_BOUND, OMNI_VIZ_TILE_MB, OMNI_MEDIA_CARVE, OMNI_VECS_MADVISE,
    OMNI_WAL_AUTOCKPT, OMNI_SIDECAR_COVER, OMNI_COMPILE_BLOCK=1 (and `compilebench`): each comment
    said the other arm was measured and rejected.
  - KEPT ON PURPOSE: OMNI_FUSED_NORM and OMNI_COMPILE_BLOCK=0 (the only switches that take the
    shapeless-compiled tower kernels and the compiled blocks out of the media path - levers for the
    open NaN below), OMNI_ASYNC_EVAL / TOK_OVERLAP / QUERY_WHOLE (`levercheck` gates), the fp16
    backbone arm (`dumpbackbone`), every escape hatch and benchmark-suite lever.
  - ~40 functions with no caller, `ThroughputTests` (timings, no assertions), `UnseatedRowTests` and
    `BrowseChaosUITests` (always skipped), the unreachable second `storemem`, the stray `s4` binary.
- THE COLD-LAUNCH MEDIA NaN IS NOT CORRUPTED WEIGHTS, and every comment that said so was wrong
  (2026-10-02, `omni-verify nansweep` over ~400 cold processes). ~1 process in 50 computes NaN for
  image/audio embeds, text never. `OMNI_WEIGHT_DIGEST(_ON_BAD)` digests all 751 tensors three ways -
  CPU bytes (FNV), a GPU-computed sum, a non-finite count - and caught processes, including one at
  60 of 60, match a clean one exactly. Ruled out, each measured: a load race (reading every tensor
  before any GPU work exists still broke a process), unwritten memory (a buffer cache filled with
  all-0xFF NaN buffers changed nothing), the compiled-graph cache (`OMNI_STAGED=1` rebuilds the
  encoders on the SAME arrays: no cure). Two modes: a low rate that `clearCache()` or time ends,
  and a total one cured ONLY by loading the weights into NEW buffers. So it depends on which buffers
  hold the weights, not what is in them: MLX 0.31.1's Metal backend, below this code. An MLX
  upgrade does NOT cure it: core 0.32.2 (mlx-swift 0.32.3), interleaved with 0.31.1 over 150 cold
  processes each, broke 2 against 5 (2026-10-03) - within chance, and still present.
  So `loadValidated` / `recoverMediaPath` are the right remedy, NOT dead defensive code: the
  reload is exactly the step that cures the total mode. Rates swing between sessions (0 in 74, then
  2 in 30, same binary); concurrency does not raise them (1 in 80 with two processes at a time).

## Upgrade check for the release after 0.14.7 (2026-10-04)

What an existing index meets on first open: the filename sidecar's new table (`layout` cd1,
contentless_delete) and ignore defaults step 3 (the hidden-name rule as a line, `addedDefaultsV3`,
one prune). `index.sqlite` is unchanged - still v5 - so Settings > Storage keeps saying "Format v5".
- The standing bench index is v4 (user_version 4, 2,677,260 files). Through the new app: v4 -> v5
  split 145 s, filename sidecar rebuilt once (54 s, no stall over 250 ms), digest 134b9ff183fd2f29
  before and after, every file kept. SIGKILL at 30 s, at 90 s (mid split) and at the v4 drop, then
  a clean run: same digest, same counts. A v5 index written by 0.14.5: sidecar rebuilt once (0.01 s
  at 240 files), digest identical before and after.
- BACK TO 0.14.5 WORKS. It keeps an existing `names` table, so it reads the new layout as current
  (store 1.4 s, same top results for a filename query), and its stale-sidecar reset (`delete-all`)
  is accepted on a contentless_delete table (checked in SQLite 3.51). Coming forward again, the
  `layout` key it leaves in place is still right.
- THE UPGRADE PRUNE ON THE OWNER'S POLICY AND ROOTS, computed over the bench index's 2.68M paths:
  9,777 files - `.xcassets` icon renders (backup 5,764, Documents ~3,600, ~/.openclaw 399), a few
  genuinely hidden files (`.pr_body_808.md`), Chromium leveldb logs. An explicitly added hidden root
  (~/.openclaw, 179,303 files) is exempt: roots are, and `roots` keeps a folder whose volume is
  unmounted, so an unplugged drive's files are judged the same way.
- FIXED, found here: an isolated run took the ignore-defaults VERSION from the user's real
  defaults (2) while its policy file lived beside the test index, so every isolated launch after
  the first re-ran step 3 and pruned with the test's roots - 800,000 rows of a benchmark clone
  opened with no folders, hidden root included. Isolated runs are current now unless
  `-omni.ignoreDefaultsVersion N` is passed. Real installs were never affected: they write the
  version after the step.
- HARNESS TRAP: SIGTERM is not Quit. The row sidecar is stamped on Quit or after 90 quiet seconds;
  an instance stopped with `kill` before that relaunches through the full SQLite scan (18-32 s on
  this index against 1.7 s adopted) and reads as a regression.

## The live index refused to open (2026-10-04)

After a 13-hour 0.14.5 session the owner's live index (355k files, 7.36M occurrences, 4.19M
contents) was refused by BOTH 0.14.5 and this build on the next open: "a recorded hole still has a
live row on it", reported as "bookkeeping is off by 280 rows" (that number compares rows with
positions and misleads - see coverageMismatchDetailLocked). Snapshot kept at
/Volumes/han2tb/omni-live-snapshot-20261004 (deleted 2026-10-05, once the repair had shipped in
0.15.0 and run on the live index); nothing was repaired by hand.
- THE SHAPE: 148 positions in `vec_holes`, each owned by exactly ONE content with live occurrences
  (31 files), contents and positions ascending together (ids 10,386,850+ on slots 4,171,257+), every
  vector unit-length, no staged copy left to compare. A delete that recorded its holes, overtaken by
  a re-add of the same content before its row removal committed.
- WHY ONLY ON REOPEN: the adopted row sidecar never asks the question, only the by-slot loader does,
  and the release had no sidecar after that session. An index that opens with such a hole keeps
  offering an owned position to the free list, which is how a live vector gets overwritten.
- THE REPAIR, at open before any loader (`releaseHolesOwnedByLiveContentsLocked`): drop the holes,
  retire the contents' keys (four 0xFF bytes before the key's own bytes, so a re-embed cannot share
  back onto bytes nobody can vouch for), mark their files changed, bump the generation so the
  sidecar is not adopted over them. A position two contents share, or a content with no file, is
  left alone and still refused. On the row layout (rank walk) the same contradiction still refuses:
  there it is genuinely ambiguous (`testAmbiguousMismatchWithHolesStillRefuses`, now pinned to that
  layout).
- PROVEN ON THE REAL INDEX, THROUGH THE APP: clones of the snapshot open (148 released, 31 marked),
  SIGKILL at 0.3 / 0.8 s leaves it untouched and at 1.5 / 3 s repaired, 0.14.5 opens the repaired
  index. Live: opened, the 31 files re-embedded on the first pass, none left marked, no retired
  content still referenced.
- KEYS ARE NOT ALL 16-BYTE BLOBS: 76,970 are TEXT starting with NUL, which `length()` reports as 0
  while they are distinct and shared. Any SQL over `chunk.key` goes through CAST(key AS BLOB).
- THE UPGRADE PRUNE, MEASURED ON THE LIVE INDEX: 21,922 of 377,035 files, exactly what the policy
  excludes (xcassets 7,103; Chromium web-app icons 5,096; W&B logs 1,027; Sphinx `_build`; Chromium
  extension files). The estimate from the September bench clone (9,777) was the wrong index.
- FIXED: the ignore-defaults version was recorded before the store opened, so a refused open
  consumed the step and its prune would never run; it is recorded when the prune finishes now.
- OPEN: the write-path race that records a hole while a re-add revives the content. The repair makes
  the state survivable; the race itself is not yet found. (2026-11-06: one route found and closed,
  "The implicit state machines"; whether it is the only one is not proven.)

## The search model ships merged, from GitHub (2026-10-05)
- The app downloaded the Hugging Face checkpoint and adapter and merged them on every load, on each
  Mac's own GPU. The merge is weight arithmetic with nothing machine-specific in it, so release
  `embed-weights-v1` carries its result: `omni-verify exportmerged` writes WeightStore's merged
  dictionary, reloads it and checks all tensors bit-identical (nano 751, small 1,095).
- PROVEN EQUAL: search digest `134b9ff183fd2f29` on the 9.7M-chunk bench index with the exported
  nano and with nano as downloaded through ModelDownloader; the small text fixtures match the
  Hugging Face path to the last printed digit.
- model.safetensors ships as 1.9 GB byte parts (a release asset is capped at 2 GiB), joined into a
  `.partial` file that resumes at part granularity and must match the manifest's SHA-256.
- A MERGED FILE NEVER TAKES THE ADAPTER AGAIN: WeightStore skips it when the safetensors metadata
  says `omni=retrieval-lora-merged`. Positive control: the same file without that label, beside the
  adapter, merges twice and the digest becomes `a894f04bcf56e503`.
- Hugging Face remains the fallback, used only when the release manifest cannot be fetched;
  installs already holding the Hugging Face layout keep loading it and merging at load.


## One open store per index (2026-10-06)
- SWITCHING AUDIO ON MID-SESSION SHOWED THE REPAIR SCREEN until a relaunch. A tower that is not
  loaded needs a model reload, and the reload reran bootstrap, which opened a second VectorStore on
  the index the first one still held: the vector file's flock is exclusive per open file and only
  released in close(), so the second store could not map it and refused ("bookkeeping off by 120
  rows" on the live index, a misleading reason). Switching audio off again converged against the
  old engine and changed nothing; Retry and Repair hit the same lock.
- bootstrap now keeps the open store when the index path is the same; a different index is opened
  fresh and the old one closed. A tower switched on does not rerun bootstrap at all: reloadEngine
  loads the new engine while the old one keeps serving, then swaps it under the indexing hold.
  Recovery and moving the index release the open store first (releaseOpenIndex), since each works
  on the files directly.
- Reproduced and verified on a clone of the live index with `kind:audio:on` in PerfScript: before,
  `bootstrap failed-index`; after, a second `launch ready` and searches answering. The failed open
  deleted the row sidecar (rebuilt at the next launch) and wrote nothing else ("nothing modified").

## No repair screen (2026-10-06)
- Han: repair only when necessary, automatic, critically correct, never a consent prompt. The
  failed-index screen with Retry / Repair / Reindex is gone. The store now says WHY it refused, as
  three error cases, and the app acts on each without asking:
  - `storeUnavailable` (the vector file locked by another process, an unreadable file, sqlite
    cannot open): a waiting view with the reason, retried with backoff 2 s doubling to 30 s.
  - `storeNeedsSpace` (an upgrade blocked on free disk): the same wait.
  - `storeNewer`: an update view (Check for Updates), never a rewrite in an older format.
  - `store` (the bookkeeping refuses): VectorStore.repairIndex; repaired, or consistent, gets one
    more open; anything else, or a second refusal, deletes the index files and rebuilds from the
    user's files. The index is derived state: everything a rebuild deletes is re-derived from disk
    (search history and bookmarks are prefs, clipboard and OCR transcripts have their own folders).
  - A refusal calls `abandon()`: closes the handles and releases the lock, writing nothing, so the
    next attempt is not refused by the store that just gave up.
- A COVERAGE CLAIM PAST THE END OF THE VECTOR FILE is provable on v5 and is now corrected at open.
  A content's blob is cleared only once its vector is durable at its slot, so the claim must reach
  exactly past the highest slot of an unstaged content (correctSplitCoverageClaim; also what
  repairIndex runs). The count-based derivation cannot do this on a migrated index: its contents
  outnumber its positions (132 slots shared by two contents on the live clone, from the v4 fold),
  so it asks the file for more positions than exist and declines. Positive control: with the proof
  off, the migrated fixture refuses "off by 103 rows"; with it on, it opens with the same digest.
- Verified through the app on damaged clones of the live index (3.73M contents):
  - claim +500 past the file: `coverage claim corrected 3730648 -> 3730148 from the content
    slots`, ready, searches answering; search digest 7e8e2571b665a25d, identical to the undamaged
    clone opened the same way.
  - vector file truncated to 1 GB (vectors really gone): refused, repair could not prove it,
    rebuilt from files automatically, ready; `.omniignore` kept.
  - two copies on one index: the second waits ("Another copy of Omni has the index open."),
    retries with backoff, and opens once the first has quit.
- An unmappable vector file is "unavailable" only when another process holds its lock or it cannot
  be read. A file SHORTER than the claim maps fine at its own size and fails the claim, which is
  the bookkeeping's problem; classifying that as unavailable waited forever on the damaged clone.

## Settings under change (2026-10-06)
- Every control in Settings was flipped on a clone of the live index by `set:<name>=<value>` and
  `kind:<kind>:<on|off>[:keep|purge]` (PerfScript), which assign through the control's own setter.
  Memory, grouping, instant search, the size and length limits, iCloud downloads, tags, recents,
  history mode and retention, serving (on, port, scope, token, off), OCR width, every kind off with
  purge and with keep mid-pass, ignore apply and revert, and all three towers on in one burst. The
  index stayed ready and answered after each step; the burst converged on `engine reloaded
  vision=true audio=true` with no second bootstrap.
- What changed to get there:
  - The indexing hold (withIndexingStopped): a kind purge, an ignore prune, an engine swap and a
    bootstrap stop the writers and wait for them before touching the store, then restart once.
    Before, the purge and prune ran beside a live pass that could write back what they removed.
  - A kind switched off with its rows KEPT is not crawled, so its deleted files stayed searchable
    forever. The reconcile now drops kept rows whose file is gone from disk (Photos excluded);
    KeptKindReconcileTests fails without it.
  - The memory slider commits on release (it re-applied the MLX limit on every drag tick); the
    serving token commits on submit or focus loss (it restarted the server per keystroke); the OCR
    transcript cache moves off the main thread and is disabled while OCR runs.
  - Model Location Change checks the folder holds a model before saving it (an incomplete folder
    was saved and then passed over at load), and is disabled while indexing or a paper run holds
    the engine, as the model picker already was.
  - OmniPrefs: every preference write goes through it and is a no-op in an isolated or ephemeral
    run, so measuring never writes the user's settings.
- THREE BUGS BEHIND "SWITCHING A TOWER ON RELOADS THE MODEL SEVERAL TIMES", found in this order
  by timestamped logs and `sample`, each one hiding the next:
  - A cancelled task cut the indexing hold short. The tower reconcile ran INSIDE the debounced
    `modalityReloadTask`, and the next toggle's `cancel()` reached it: every `try? await
    Task.sleep` then returned at once, the hold's one-minute wait for the writers ran out 1.2 s in,
    and the new engine was discarded ("not installed") and loaded again. The debounce now starts the
    reconcile in a fresh task, and correctness waits use `waitUntilIndexWorkStops` (a main-queue
    timer, so a cancel cannot shorten it; also the bootstrap swap and the index move).
  - reloadEngine reported success when the hold had refused to swap, so the loop went round again
    against the engine it meant to replace. It now returns false and logs "not installed".
  - DEADLOCK IN MLX-SWIFT between two engines. `CompiledFunction.call` takes the function's lock,
    then the global `evalLock`; tracing a compiled function that calls another takes `evalLock`
    first, then the inner function's lock. `Qwen3Backbone.siluGateCompiled` is a static shared by
    every engine, and each engine's `run` gate serialized only itself, so warmText on the new
    engine (tracing the query graph) and a pass on the old one locked each other, with the next
    weight load and every search queued behind them. Sampled live, three threads in
    `__psynch_mutexwait`. The gate is now process-wide (OmniEngine `run`); the GPU runs one forward
    at a time anyway. The OCR lane uses no compiled functions, so it is outside this.
  - The reconcile is single-flight: one loop, later calls mark it dirty. Measured on the live clone,
    image, video and audio switched on 0.3 s apart: two loads (vision, then vision and audio, since
    audio arrived after the first had started), each installed within 3 s of its toggle in two
    runs; audio off-on-off-on in 1.2 s: one load. Before: three loads with the old code, five with
    only the single-flight loop, a hang with the per-engine gate.

## A deleted folder stayed counted (2026-10-07)
- Report: after `rm` of a large indexed folder the sidebar count did not move. Measured with an
  isolated instance on a scratch root (`dumpui` now carries `folderCounts`, `indexing`,
  `indexedFiles`), deleting a folder:
  - idle: 2.0 s (the watcher's 1.5 s latency plus the reconcile) - fine.
  - during a full pass: 31 s. A pass holds watcher events up to `fsWaitLimit` (floor 30 s), then
    pauses to drain them.
  - during a watcher reconcile (a 20,000-file drag-in): until the reconcile ended, 95 s here and
    unbounded in general. The reconcile has no wait limit, and update() deletes only after it
    embeds. The sidebar also showed no progress at all for the drag-in itself: a reconcile has no
    progress callback, so the stats refreshed only when it finished.
- Fix: a delete does not wait. Vanished paths are removed straight from the store
  (`Indexer.removeVanished`: no crawl, no decode, no model, the same root protections as
  update()) and stay queued, so the reconcile that drains them later removes any row a writer
  stored for a file it decoded before the file went. The store serializes the writes, as it
  already did for Move to Trash from the app.
- THE OLD HALF OF A RENAME MUST NOT GO EARLY: its rows are what the new half copies its vectors
  from. FSEvents flags measured on a scratch tree: `rm -rf` reports every path removed (X), never
  renamed; a move out of the tree (the Trash) reports only the old path, renamed; a rename inside
  the tree reports both halves, renamed, in one callback. So a renamed-away path is removed at once
  only when nothing in its callback was renamed in; otherwise it waits for update().
- While a reconcile runs, the stats refresh every 1.5 s from the rate sampler, as a pass's do.
- After, same scenarios: idle 2.1 s; mid-pass 0.4 s (was 31 s; final count 85,000 = files on
  disk); a 30,000-file folder deleted during a 20,000-file drag-in, 1.5 s after `rm` returned (was
  the whole reconcile; settled at the exact expected 40,000); a 20,000-file folder renamed during a
  drag-in: no dip in the count, `dedup=20000 tokens=0`, old prefix removed after.
- TRAP: the watcher closure is written inside @MainActor AppModel, so without `@Sendable` on
  FSWatcher's callback it is inferred main-actor isolated, and the first nested closure in it
  (`contains { }`) trapped in `swift_task_checkIsolated` on the watcher queue. Crash on the first
  event with a present path; the unit tests do not run the watcher, only the app did.

## Review of the write, watch, search and tag paths (2026-10-07)
- Five read-only reviews (watcher, search, tagging, pass and UI state, Swift 6 isolation), then
  every finding checked against the code, and the ones that could be measured measured on scratch
  roots and on the live-index clone (310k files, 7.0M rows, 96k holes, sign-bit base).
- WRONG RESULTS:
  - GPU dead-occurrence mask cached on the folded row count, which a delete does not change:
    after the second delete a query whose best match was deleted came back EMPTY (fused path).
    `deadRows` now drops it on every change. DeadMaskAfterDeletesTests fails without it.
  - A re-tag ran update() with no roots, so every ancestor up to "/" met the ignore rules and a
    file under a folder named Library, build, Caches... above its root was deleted from the index.
    Photos assets were queued for re-tag too, and update() read an asset as a deleted file.
  - A folder removed while its events were queued came back: the drain re-embedded paths under no
    root, and no pass purges outside its own roots. The drain keeps only paths under a live,
    unpaused root, or gone.
  - Deletes in a paused folder were dropped; they now go through the delete lane.
  - Tags off during a re-tag batch stored empty tags over existing ones; the batch is cancelled.
- CRASH: DropIntake's file-promise reader (Mail attachments, some browser drags) was a
  main-actor closure called on a background OperationQueue - the FSWatcher trap again, but on
  entry (an ObjC block not marked Sendable). It runs on .main now.
- WORK THAT WAITED WITHOUT A BOUND:
  - A re-tag that gave way to a search never drained what queued behind it (file events, added
    and removed folders) until the next file event.
  - A catch-up pass (a folder's first index) had no event wait limit: a save elsewhere waited for
    all of it. enforceEventWaitLimit covers catch-ups and runs from the rate sampler's timer, so a
    single long file no longer holds it off. Pausing a folder now stops its catch-up.
  - Photos changes during a full pass were drained only if a file event happened to be pending;
    the pass completion now runs the whole deferred chain.
  - Deletes during an indexing hold or paper run are held and applied when it ends.
  - A removed folder stayed on screen through the VACUUM; results, counts, filename index and
    browser refresh as soon as the delete commits. Kind purges refresh results and browser too.
  - The filename index learned a catch-up's files only on some later reconcile; markIndexed now
    runs at catch-up completion and the minute tick covers any write in flight.
- THE DELETE LANE COST DEDUP for copy-then-delete moves (another volume, cp + rm, sync clients):
  3,000 files moved, 136 deduped, 2,864 re-embedded (890k tokens, 13 s). A gone path now waits
  for update() when something arriving has the same name (queued, in the batch, or crawled by
  it): 3,000 of 3,000 deduped, 0 tokens, settled in 3 s. A delete during an unrelated drag-in
  still lands in 1.7 s.
- A tree delete ran deleteUnderFolder per subdirectory, each a scan of every row; gone paths are
  collapsed to their topmost (a root never absorbs its children).
- RECONCILE LOOP: with the index inside a watched folder (a moved index, a home-folder root), the
  reconcile's meta write was the next event: 40 reconciles a minute while idle, each rescanning
  stats and re-running the search. Own-data paths are dropped at the watcher, and a reconcile that
  changed nothing writes and refreshes nothing: 0 a minute.
- WRITE AND SEARCH COST AT SCALE (live clone, one-file save every 10 s, searches every 0.3 s):
  - proactiveRefoldLocked checked mlxBase and quantBase but not bitBase, so on a sign-bit base
    every write rebuilt all 3.9M slots: 390-545 ms per one-file save. Now 5-11 ms.
  - The orphan-slot mask was keyed on mutationGen, so the first search after any write walked
    every slot: 113-125 ms. It is now keyed on the dead set and structural changes, with appends
    checked incrementally (a freed slot reused by a new content is dropped from the list).
  - First two searches after a write: p50 318 ms, p90 492 -> p50 23 ms, p90 201 (the first write
    of a session builds the free list once, ~170 ms). Other searches p50 25 -> 23 ms.
  - searchreal on a bench clone: digest 134b9ff183fd2f29, p50 4.2 ms, unchanged.
- Measured and left: filename-index refresh 0.13 s per reconcile on 310k files; a 30,000-file
  delete raises searches to 40-56 ms (one 189 ms) for ~4 s; stat tick 2 ms per root.
- Follow-up the same day (measured in an isolated instance, scratch roots):
  - Dropped or coalesced events (MustScanSubDirs, User/KernelDropped) and RootChanged (a root
    deleted, moved, unmounted, mounted again) queue a catch-up of every root they touch, which
    removes files that are gone as the launch pass does. Not triggered live: macOS cannot be made
    to drop events on demand; the catch-up's purge is the tested one.
  - Pause covers a catch-up and a reconcile (userPauseIndexing sets .paused, which every restart
    path checks). 30,000-file catch-up: paused, 0 files in 10 s; resumed, finished at the exact
    count. A full pass now drops queued catch-ups it covers instead of walking them again after.
  - A reconcile running past 2 s shows a ring and "Updating..." with Pause, not "Up to date" and
    an Update button that cancelled it.
  - The event wait limit covers a watcher reconcile too, and update() embeds event-named files
    before crawled ones: a save during a 20,000-file drag-in was in after 32.8 s (was the whole
    drag-in), during a 30,000-file catch-up after 31.1 s (was the whole catch-up). The drag-in
    kept what it had stored and finished at the exact count.
  - Clearing the clipboard deletes its rows at once instead of cancelling the pass (with a
    discard) and re-walking every folder. Not run live: an isolated instance shares the real
    clipboard-history folder.
  - Paused-folder delete, in the app: reflected in 2.1 s.
- The last four, same day:
  - A DIRECTORY EVENT IS CRAWLED ONLY WHEN SOMETHING ARRIVED. Measured flags: chmod `D o`, touch
    `D i o`, xattr `C D x` (Created lingers on a recent directory); mkdir `C D`, a move in `R D`,
    a copy in `C D x o`. Files changed inside a directory report themselves. A present directory
    without Created or Renamed is dropped at the watcher (FSWatcher.Flags.metadataOnlyDirs):
    chmod, touch and xattr on a 30,000-file folder now start no reconcile at all; a folder moved
    in is still crawled and indexed.
  - VACUUM YIELDS TO SEARCH. compact() runs it interruptibly: a search calls sqlite3_interrupt,
    the rewrite rolls back whole, the search runs, and the rewrite is owed and retried once no
    search ran for the activity window. VacuumYieldsToSearchTests: with the interrupt disabled
    the search waited 1.07 s behind a 0.88 s rewrite; with it, under half. The open-time repack
    and the v4 upgrade VACUUM are not interruptible (they record completion after it).
  - GENERATE TAGS HAS ITS OWN WAIT LIMIT, 3 s: past it the pass, catch-up or reconcile pauses
    (keeping its work), the batch runs, the work resumes. Mid 30,000-file catch-up the batch ran
    3.6 s after the request; the catch-up resumed and finished at the exact count.
  - THE LABEL CACHE IS KEYED BY THE WEIGHTS: `tags-d<dim>-<id>.cache`, id = SHA-256 of the
    safetensors header and 16 slices of 64 KB (OmniTagger.modelIdentity, ~1 MB read), so a
    re-download keeps it and another checkpoint of the same width builds its own. The width-only
    cache of earlier releases is ADOPTED, not rebuilt (one checkpoint per width ever shipped):
    measured on a copy of the real one, renamed with its prior, no rebuild.

## The model stamp wiped indexes it should have kept (2026-10-07)
- The index's `embedding_version` named the model by model.safetensors' SIZE AND DATE. A stamp
  that disagreed set indexObsolete, and the launch pass, which starts on its own after warm-up,
  ran with force: wipeChunks, then every file through the model again. Nothing asked.
- Reproduced on a copy of the nano model and a 5,000-file scratch index: `touch` on the weights
  (identical bytes), relaunch, and the count went 0 -> 5,000 over 20 s of re-embedding. On the
  real 2.7M-file index that is days, with search mostly empty meanwhile.
- What changes the date with the weights untouched: a re-download (and since 0.15.3 a
  re-download fetches the MERGED release weights, a different file of the same vector space, so
  any pre-0.15.3 install that re-downloads was rebuilt), a copy that does not keep dates, a
  restore that does not, anything that rewrites the file.
- And the other way round, a race: indexObsolete is assigned by the async stats refresh, and the
  launch pass stamps the fingerprint as it starts. A pass that started first would have stamped
  an index of the OLD weights' vectors as the new ones', and nothing would ever rebuild it.
- Now: the stamp is the embedding code and the dimension only. The weights are judged by what
  they produce: a PROBE, one fixed text embedded at every pass start and stored as meta
  `space_probe`; at bootstrap, before anything can write, the loaded weights embed it again and
  cosine >= 0.999 means the same space. The pass forces a rebuild from that verdict directly.
- An index from before the probe: stamp unchanged -> adopted. Otherwise up to 3 small text files
  unchanged on disk are re-embedded fresh (no dedup, no chunk reuse) and compared chunk by chunk
  with the stored vector of the same chunk key (Indexer.sameVectorSpace; cosine >= 0.995, bf16
  storage). Only with nothing to compare does the model variant decide (one checkpoint per
  variant has shipped). Adopted = probe and new stamp written, nothing re-embedded.
- Measured in the app on the scratch index (cosines from the perf log):
  - old stamp, model unchanged: adopted, no re-embed;
  - probe present, weights touched: probe cosine 1.000000, no re-embed (twice);
  - old stamp with another date, no probe: "re-embedded files match their stored vectors",
    adopted, no re-embed;
  - stored probe from other weights (a random vector): cosine 0.077, rebuilt 0 -> 5,000; the
    next launch read cosine 1.000000 and left it alone.
- VectorSpaceProofTests: the original embedder proves true, another of the same width false, and
  an index whose files all changed returns nil rather than a guess.
- PRE-RELEASE UPGRADE TEST on clones of the live index (310,472 files, 7.0M rows, stamped by
  0.15.x): with the installed model the stamp matched and it was adopted, nothing re-embedded,
  searches answered, the tag cache adopted, ready in 12.7 s (10.8 s of it the store load). With a
  `touch`ed copy of the model in a folder not named "nano" IT WIPED: the file proof found nothing
  to compare, and the fallback compared the variant label, which the app derives from the folder
  NAME ("small" here) - so "could not compare" became "different". Two lessons, both fixed:
  - Almost nothing on an older index compares by chunk key: files indexed before
    content-defined chunking keep their grid chunks (a disjoint key space) until edited. 64 of
    64 candidates, 268 fresh chunks, 0 keyed. The proof now also compares files that are ONE
    chunk on both sides (the same text whichever chunker cut it: 1.0000 for the same weights)
    and, failing that, file means, judged by MEDIANS with a gap between the thresholds.
    Measured on the clone: same weights exact median 1.0000, means median 0.9795; the model
    without its retrieval adapter (a same-width relative) exact median 0.9218, means 0.8546,
    probe 0.8779. ~0.59 s, once per older index.
  - A WIPE NEEDS EVIDENCE. Undecided keeps the index (adopted, logged). And a probe between 0.9
    and 0.999 asks the files before anything is wiped: a toolchain could move one short text's
    vector by itself. Nudged probe at 0.9954: files matched, kept. Adapter-less model: probe
    0.878, rebuilt. touched copy of the same weights: "re-embedded files match", kept.

## The memory setting is headroom (issue #27, 2026-10-07)
- Report: 117 PDFs indexed with Maximum memory at 1 GB; the system UI stuttered during indexing and
  stayed sluggish after Omni quit, until a reboot (search fields, Cmd-Space).
- Measured, 111 PDFs, fresh index each: at a 1 GB cap indexing took 21.8-22.7 s against 15.5-17.6 s
  at 6 GB, with TWICE the CPU (33.3-34.9 s against 15.9-16.9 s), and the footprint still reached
  3.0-3.1 GB. Sampled: the hottest frames were MLX's allocator spinning - syscall_thread_switch,
  the allocator mutex, get_memory_limit/get_active_memory, wait_for_one. A cap below what is
  already resident (nano weights alone 2.2 GB) cannot be met, so every allocation waits, yields and
  retries. That plus GPU load is the stutter on a small Mac; what lingers after quit fits the
  system having swapped other processes out under the pressure (paged back on first touch: the
  search fields and Spotlight are what they touched). Omni writes nothing Spotlight indexes
  (0 items under its data folder) and no metadata on user files.
- The setting is now HEADROOM on top of what has to be resident (omniSetMemoryHeadroom): MLX's
  limit = resident (weights + the index's GPU base, measured at rest after load and warm-up, the
  index part followed on the stats tick) + a 512 MB working floor + headroom; the buffer cache is
  half the headroom; batch budgets scale from 3 GB + headroom, so the 3 GB default reproduces the
  tuned 6 GB batching exactly. Headroom is held under half of physical memory less model, index and
  the app's own baseline, so no setting can be what pushes the Mac into swap. "Unlimited" is gone.
  The old total cap moves over once: C -> C - 3 GB (6 -> 3, identical), 1 GB -> none, Unlimited ->
  the most that fits.
- Same 111 PDFs, interleaved, two rounds:
    old 6 GB cap:     17.6 / 15.5 s, CPU 16.9 / 15.9 s, peak 5.7-6.1 GB
    new 3 GB (default) 17.6 / 15.5 s, CPU 16.5 / 16.3 s, peak 5.8-6.1 GB
    old 1 GB cap:     22.7 / 21.8 s, CPU 34.9 / 33.3 s, peak 3.0-3.1 GB
    new 0 headroom:   16.5 / 16.5 s, CPU 22.1 / 22.4 s, peak 3.3 GB
    new 1 GB:         15.4 / 15.5 s, CPU 17.5 / 17.2 s, peak 4.4-4.5 GB
- THE DEFAULT IS 1.5 GB, measured on 11,640 files of every kind (1,500 images, 30 audio/video, 111
  PDFs, 10,000 text; tags on), fresh index each, two interleaved rounds, then a folder map of the
  images and five searches:
    0 GB    180-206 s  CPU 4:47-5:20  peak 4.2-4.7 GB   (512 MB floor: the allocator spin again)
    0 GB    150-152 s  CPU 3:23-3:27  peak 4.5 GB       (1 GB floor - now the floor)
    0.5 GB  146-170 s  CPU 2:37-2:48  peak 4.8 GB
    1 GB    143-153 s  CPU 2:29-2:34  peak 5.7-6.0 GB
    1.5 GB  139-162 s  CPU 2:17-2:31  peak 6.1-6.5 GB
    2 GB    138 s      CPU 2:12-2:13  peak 6.5 GB
    3 GB    135-157 s  CPU 2:13-2:21  peak 7.4-7.8 GB
  Searches 6-9 ms and folder-map fits 73-95 ms at every setting from 0.5 up (128 ms at 0). 1.5 is
  the smallest that matches 3 on time and CPU, for about 1.3 GB less peak.
- Migration: the old default was written on every first launch, so a stored total equal to the
  Mac's old default (min(6, max(2, 40% of RAM))) becomes the new default, not 3 GB; any other value
  was a choice and becomes C - 3 GB.
- The scan mode (full base vs compact replica) no longer follows the setting: its ceiling is a
  quarter of the old default total for the machine (VectorStore.fullBaseCeilingBytes), so headroom
  is speed only and never changes which candidates a query sees.

- REFINED (same day): the default follows the model, the slider stops where more stops helping,
  and pressure takes headroom away. Fresh index each, 11,640 files of every kind, interleaved:
    nano   0 GB 147-175 s peak 4.8 GB | 0.5 145-146 s 5.3 | 1 143 s 6.1-6.2 | 1.5 141 s 6.6-6.7
    small  0 GB 426-429 s peak 6.0 GB | 1.5 414-417 s 8.3-8.8 | 3 408-409 s 9.6 | 6 409 s 11.3
  Default nano 1 GB, small 1.5 GB: within 2% of the fastest. By the variant, not by the measured
  weights, which read 1.93 GB in one nano run and 2.28 in another and round to different steps.
  A setting is stored only when chosen, so a default that moves with the model is not frozen.
- Nothing gains past 3 GB, measured three ways: 10,000 text files 34 / 34 / 33 s at 1.5 / 3 / 6;
  a scanned PDF 7-10 s at 1.5 / 3 / 9 with no order; a 60,000-point folder map gets SLOWER (fit
  627 ms at 1.5, 557 at 3, 778 at 6, 1,092 at 12, 1,711 at 21 - landmarks scale with the budget).
  The slider stops at 3 GB (headroomUsefulCeilingGB) or half of RAM less the required, whichever
  is lower.
- A 512 MB cache floor (OMNI_CACHE_FLOOR_MB): with no cache MLX frees and reallocates every batch.
  Small at 0 headroom: 478 s, CPU 7:32 without it, 426 s, CPU 3:53 with it.
- Memory pressure (DispatchSource, warning or critical): headroom drops to 0 and the buffer cache is
  cleared at once; it comes back after 30 s at normal. Verified in an isolated instance with the
  perf script's `pressure:` step: "headroom 0, cache cleared", then "headroom back to 1.0 GB".

## Date and type filters on the agent tool (MCP, 2026-10-07)
- `search` takes `modified_after`, `modified_before` (ISO 8601 date, local midnight, or date-time)
  and `ext` (case and leading dot ignored). Malformed dates and a reversed range are tool errors
  that say what is expected. SearchFilter gained `until` (modified < until), applied at every
  place `since` was, including the quantized mask (its cache key carries the rounded-up cut).
- In an isolated instance, 11,640 files with three backdated to 2025-01-15: before 2025-02-01 gives
  those three plus the older PDFs; 2025-01-15T00:00Z .. 2025-01-16 gives exactly the three;
  `ext: ".PDF"` with after 2025-01-16 gives only later PDFs. DateRangeFilterTests covers full-base
  and quantized scans with a control that the unfiltered query does return the excluded files.
- The HTTP search route takes `until` (epoch seconds) alongside `since`.

## Long text files are read to the end (2026-10-07)
- A text file was read to FileExtractor.maxTextBytes (2 MB) and the rest never indexed: a 100 MB
  chat export was searchable in its first 2%. Now storeStreamedText reads 2 MB windows, cuts each
  with the same content-defined chunker, holding the last piece back to be cut again with the next
  window, so the chunks and keys are the ones a whole-file cut makes (TextStreamTests checks the
  key sets are equal). Line locators run on across windows.
- Two phases. Embedding first, with the file's old rows untouched - unchanged chunks are reused
  from them - and finished chunks spilled to a temp file, not memory. Then the spill is written a
  window at a time: the first replaces the file's rows, the rest append (replaceMany keepExisting),
  modified = 0 until the last write carries the real mtime. A cancel while embedding leaves the
  index as it was; one while writing leaves the file reading as changed, redone next pass.
- The content key hashes the whole file. Files cut by older versions are re-read once: the first
  pass after upgrade does not trust "unchanged" for text over 2 MB until a full pass has finished
  (meta `text_streamed_v1`).
- In app, 100 MB JSONL (212,892 lines): indexed in ~190 s, footprint 3.9-4.2 GB throughout (flat),
  49,829 passages, the last line's marker found at "Line 212892". Appending 100 lines: one update,
  8.4 s, the new text found at its line. Positive control: with streaming off, the test stores 659
  of 1,731 chunks.

## The read lanes raced on first use (2026-10-07)
- The full suite died once with SIGTRAP in `_os_object_retain` under onReader, from
  BrowseReaderTests.testConcurrentBrowsesAgree. The two browse lanes were `lazy var`s; Swift lazy
  initialization is not thread-safe, so two first browses each built a lane and one thread used a
  queue already freed. In the app, the first sidebar count and the first folder listing race the
  same way. Built in init now (a queue each; the connection still opens on first use).
  ReadLaneRaceTests (300 fresh stores, 8 concurrent first browses each) crashed 3 of 3 runs before,
  passes 3 of 3 after.

## Open a result where it matched (issue #26, 2026-10-07)
- Preview has no public way to open at a page: no URL fragment, nothing in its dictionary, and
  "Go to Page" by GUI scripting needs Accessibility. The open-documents Apple Event's documented
  keyAESearchText parameter (what Spotlight sends) is honoured: a phrase from page 10 of a 48-page
  PDF opened it at "Page 10 of 48", highlighted. A phrase with a straight apostrophe against the
  PDF's curly one found nothing, so the phrase is plain words only.
- OpenAtHit: a PDF hit with "Page N" opens with a 5-10 word phrase that occurs on that page and no
  other (checked over the document's words, then confirmed with PDFKit's own search), started
  from the matched chunk's words; text hits with "Line N" carry keyAEPosition, the line convention
  code editors honour. TextEdit honours neither (measured) and opens as before. Measured in the
  app: Return on the result opened Preview at page 10 with the chunk's first words highlighted.
- The phrase costs a pass over the document's text, ~2.4 ms a page (168 pages: 0.4 s): computed
  when the row is selected (prefetch), cached per file version and page, and bounded at 1 s on
  the open, past which the file opens plainly. A scan has no text and opens at page 1, as before.
- FOLLOW-UP (2026-10-08, the reporter on macOS 15.8.1, a ~900-page textbook): big PDFs opened
  plainly. The pass read EVERY page before testing a phrase, so past ~400 pages it always ran out
  its 1 s budget, whatever the page. Measured on a generated 1,799-page PDF: the old code gave up
  at pages 11, 327 and 857 (2.5 s unbounded). A search lands on its first match, so the phrase only
  has to be absent from the pages BEFORE the target: page 11 in 17 ms, page 327 in 430 ms, and
  PDFKit's check is now one forward search that stops at its first match (it collected every
  match in the book). The page text is kept per document (last four), and a prefetch - row
  selected, or a passage hovered - gets 8 s: page 1,701 prefetched in 2.2 s, then opened in 0.1 ms,
  and another passage of the same book in 92 ms.
- Passage rows (the expanded card) did nothing on double-click; they now open the file at that
  passage's page or line.
- REPORTED, NOT REPRODUCED (no macOS 15 here): on 15.8.1 Preview puts the phrase in its find field
  without running the search, where 26's Preview searches and lands on the page. The event is the
  same either way, and there is no other public way into Preview.

## Search while long files stream (2026-10-08)
- Seen on the live index during 0.15.7's first pass: searches 20 ms to 11 s, median 103 ms (Oct 3
  served searches: 32-98 ms). A sample of the app during a slow one: 658 of 662 ms inside
  `VectorStore.search`, none in the query embedding. Not GPU contention: index upkeep the
  search did itself, or waited for, on the store queue.
- Reproduced headless: `mutbench <db> --stream <paths> 40 6 1200` on a clone of a 7.5M-row v5
  index (launch-film-index, copied to the internal SSD - the external volume was busy with the
  live app's own catch-up), 288k rows written as 2 MB windows, a search every 50 ms. Vector file
  pre-read, or cold page faults (gather 63 ms) dominate. No writes: p50 9.7 / p90 15.8 / max 17.6 ms.
  With writes: p50 76 / p90 358 / p99 1,191 / max 1,679 ms, 3 over 1 s.
- Four holders of the queue, each fixed:
  - WAL CHECKPOINT. Deferred while searches were active, so the WAL grew to the 256 MB hard cap
    and a TRUNCATE inside a write held the queue 1.2-1.5 s. Now a PASSIVE checkpoint on its own
    connection (Checkpointer), then a RESTART once fully copied, never on the queue; past 1 GB the
    old TRUNCATE remains as a valve. A/B on the follow-up: none grows the WAL to 1.1 GB and trips
    the valve twice a run; RESTART and TRUNCATE both cap it near 300 MB with no measurable speed
    difference. A fresh connection must read once before it sees WAL mode: the first version's
    checkpoints returned -1 frames and did nothing.
  - ORPHAN SLOTS. The cache survived only writes that added no slot and killed no row, so during
    the stream every search walked all rows against the dead set: 100-140 ms. Now a live-row count
    per slot, folded forward from `deadLog` and the appended rows; full rebuild only on a remap or a
    shrinking dead set, and over a flat mask. `OrphanCacheEquivalenceTests` compares it with a
    rebuild after 400 random operations; with deaths ignored it fails at once. Peak 30 ms after.
  - COVERAGE STAMP. When it ran through after maxYieldToSearch it took a full 50k-row slice,
    ~1.07 s on the queue. Capped at 5k rows while searches are active.
  - The fold itself was fine: incremental, 15-44 ms.
- Back to back, old and new binaries alternating on identical clones (the machine was busy, so
  only pairs compare): p90 355-367 -> 146-149 ms, p99 894-1,307 -> 408-543 ms, over 1 s 2-5 -> 0,
  writes ~6,000 -> 7,200-7,400 rows/s. The median does not move (~80 ms): it is the wait behind
  one 1,200-row write, which this bench issues back to back; the app writes far less often.
- searchreal on the bench clone, interleaved: same digest 134b9ff183fd2f29, latency equal.
- Other systems do the same: delete bitmaps updated on write, rebuilds in the background with the
  old structure serving (Milvus, Lance, Qdrant, Lucene, FreshDiskANN). None recompute on the query.
- MLX + `exit()`: a benchmark that exits while an idle fold is queued segfaults in MLX's
  scheduler during static destruction. mutbench ends with `_exit`, as the app does.

## Long logs and data files keep the 2 MB cut (2026-10-08)
- 0.15.7 read every long text file to the end. On the live index that was 1,311 files past 2 MB
  and 15.5 GB of new text: .log 7.7 GB (agent runs up to 946 MB), .jsonl 5.0 GB, .json 2.0 GB
  (a 929 MB cache, model weights, tokenizers), everything else 0.8 GB. At 1,800 characters a
  chunk that is up to ~8.6M chunks on a 7.6M-chunk index, and hours of embedding.
- Now .log, .json, .jsonl and .ndjson past 2 MB keep their first 2 MB unless Settings > Content >
  Long files > Logs and data files is "Whole file"; prose and code are read to the end as before.
  Their content key hashes what is indexed: the first 2 MB, the pre-0.15.7 key.
- The meta key `text_streamed_v2` holds the policy last applied (`data=0|1`). While it differs, a
  full pass re-reads every long text file whatever its mtime - to the end or back to 2 MB - from the
  stored vectors. In app, the 100 MB export.jsonl streamed by 0.15.7: 49,834 -> 994 passages in
  ~6 s. Keyed per policy first, switching back found its old key set and cut nothing
  (TextStreamTests.testLongDataFilesFollowTheSetting).


## Heavy CRUD review (2026-10-08)
- Every bulk write and maintenance path, timed from the reader's side: `mutbench --crud <op>` on a
  fresh APFS clone of the bench index (9.7M rows, 2.68M files, 6.2M contents; settled first with
  `--crud settle`: split built, v4 dropped, holes reclaimed), a search every 50 ms and a folder
  browse every 250 ms, 8 s after the op. Fresh clones start with a cold page cache, like a store
  after a reboot. Baseline is 0.15.8's store code in the same harness.

  | op (cold clone)                  | before: op / worst search | after: op / worst search |
  |----------------------------------|---------------------------|--------------------------|
  | re-index 5,000 files (256/batch) | 12.9 s / 1,096 ms (20 > 250 ms) | 12.6 s / 468 ms (1)  |
  | rename 2,000 files               | 6.2 s / 692 ms            | 7.6 s / 435 ms           |
  | delete 100k files, one call      | 19.4 s / 19,377 ms        | 43.3 s / 473 ms          |
  | delete 100k files, 5k batches    | 37.9 s / 4,717 ms (20 > 1 s) | 53.7 s / 463 ms       |
  | remove a 2.36M-file folder       | 36.1 s / 33,249 ms        | 248 s / 856 ms           |
  | turn images off (570k files)     | 24.3 s / 24,304 ms        | 21.8 s / 137 ms          |
  | turn .json off                   | 18.5 s / 18,559 ms        | 55.2 s / 877 ms          |
  | stream 288k rows (pairs)         | p50 69 / p99 170-240 ms   | p50 8.6 / p99 62-68 ms   |

  Browsing never waited (its own connections). searchreal on the clone: 134b9ff183fd2f29,
  p50 3.6 ms. The bulk deletes take longer end to end and no longer hold anything for long.
- What held the queue, and the fix for each:
  - ONE TRANSACTION PER BULK DELETE. Deletes cost ~0.38 ms a row cold in SQLite (0.032 warm),
    so 100k files held the queue 19 s. Now `deleteFilesInSlices`: slices sized by rows + files to
    ~100 ms each, each its own complete delete (holes, SQL, tombstones), queue released between.
    Folder, kind and extension deletes resolve file ids once (with each path's stored hash, so
    a reload between slices skips a file rather than deletes another) and slice too; the
    folder's single transaction still runs once, over what is left. A file is one kind (0 of
    2.68M mix), so a kind purge is a file delete - the old one also joined on `chunk.kind`,
    which has no index (9.8 s of its 24 s).
  - COLD PAGES UNDER THE LOCK. `PageWarmer` reads what a slice will touch - occurrences, contents,
    snippets, key/slot/occurrence index entries, file and dedup rows - on 4 read-only connections
    first: 0.044 ms a row held instead of 0.38. One connection made the total 2.8x slower than the
    single transaction; four bring it to ~2.2x.
  - BIG FILES. Slices are by rows because a .json of 5,034 rows was a 1.3 s slice. A file of more
    rows than a slice is peeled (`shrinkFileLocked`): highest ordinals first, files.modified = 0
    meanwhile (the streaming writer's "unfinished" mark), so a crash mid-peel re-reads it.
  - REPLACES. replaceMany runs as ~100 ms sub-batches, warmed and peeled the same way; dims are
    checked for the whole call first. Not with keepExisting (a retry would append twice).
  - THE SLOT -> ROWS CSR was keyed on the mutation generation: 33 ms rebuilt in every write AND in
    the first search after it. That was most of the stream's 69 ms median, which the note above put
    down to waiting behind the write. Now keyed on `occStructGen` and extended by appended rows.
  - THE FOLD repacked patched positions one MLX call per run (150 runs, 50 ms) and, with no new
    positions, took the full rebuild. One gather-pack and one scatter now, empty delta allowed;
    the write's proactive refold also fires on the patched count.
  - CHECKPOINTS. The RESTART blocks writers while it runs, and a slice waited 942 ms in BEGIN on the
    queue; it now runs only under `WriteGate.tryHold`, which writers hold around their queue holds.
    And `checkpointIfDueLocked` read the WAL FILE size, which a restart keeps (64 MB limit), so every
    delete slice asked for a checkpoint - each ending in F_FULLFSYNC (Apple's SQLite defaults
    checkpoint_fullfsync on), which stalled snippet reads up to 570 ms. The WAL hook's frame count
    now decides, once per 64 MB of new log.
  - THE HOLE RECLAIM started mid-delete as holes passed 10%: an audit walking every slot (600 ms),
    a plan (800 ms), a copy stopped by the next slice's write - every 24 s through a folder removal.
    Now it waits for 30 s without writes and 5 min without searches, re-arms itself when those
    are what declined it, abandons its commit if a search arrived during the copy, and the audit
    counts from the orphan cache's per-slot live counts.
  - READERS. listMatching sorted all 2.68M files for 60 results: 6.4 s on the queue, now a bounded
    heap (61 ms). allIndexedPaths (filename refresh, once a minute while indexing) built 2.68M
    Strings in one 534 ms hold; now 100k files a hold.
- THE RECLAIM'S COMMIT renumbered every content's slot and reloaded the store in one hold:
  19.7 + 19.1 s on the cold clone after the image purge. A split index now reclaims by relocation
  instead: live positions at the end of the file move into holes at its start, a slice at a time
  (bytes written and msync'd, then one transaction repoints each content and records the position
  it left as the hole), and once every hole lies past every live position the claim is cut and the
  file truncated. Memory follows in place: rows take the new slot, the CSR skips a row under a slot
  it no longer holds, the orphan cache moves the live count. Same image purge, `mutbench --reclaim`:
  42 s with a 38-40 s worst search before, 14.9 s with 597 ms after (142 slices, the longest 384 ms
  cold; the cut 0.5 s, most of it collecting tombstones), the file 9.54 -> 8.67 GB either way.
  SIGKILL at 1, 3, 6, 9 and 12 s: every reopen audits clean with the same rows, the next reclaim
  finishes, and searchreal gives the same digest killed, uninterrupted, or not reclaimed at all.
  The whole-file copy remains for an index not yet on the split; the stamp waits 5 min without a
  search for it and 1 min for relocation.
- AN INDEX ON EXACT VECTORS has no coverage, and its tombstones were collected by a compaction
  inside whichever delete pushed them past the budget (5% of rows): the benchmark's 1M-row store on
  the M3 Ultra (exact below a million contents there) showed it as a p99 of 1.3 s and a worst wait
  of 1.8 s while deleting 50,000 files. Tombstones now have no budget at delete time; the stamp
  collects them once writes have been quiet 30 s and searches 60 s (collectIfIdleLocked), and a
  search skips them meanwhile.
- THE RESTART WAITS FOR THE GATE (2026-10-08, the benchmark's 1M-row store). Under tryHold a
  bulk delete's back-to-back slices left it no gap, the log grew to the 1 GB valve, and the valve's
  TRUNCATE ran on the store queue: 190-340 ms, three times per 50,000-file delete. The checkpoint
  queue now blocks on the gate (writers take it before the queue, so a waiting writer waits off
  the queue): no valve in any run since. The restart then holds the writer 0.1-2.4 s, as long
  after a 40 ms passive pass as after a 1.6 s one, so it is not the copy; repeating passive passes
  first changed nothing and once let six passes (8.9 s) run while the log passed the valve.
  Reverted to one pass. Bulk delete wall time 8.2 -> 6.9-12.8 s; searches do not see it.
- EVERY WRITER TAKES THE GATE. deleteUnderFolder's closing transaction (the directory rows, after
  the slices) did not, and its BEGIN waited out a restart on the store queue: 819 ms, a search
  behind it. It and wipeChunks are gated now.
- STILL OPEN: one snippet read in ~2,400 searches over four 1M-row runs took 2,085 ms, during a
  2.4 s restart (an earlier run of the code before these changes had a 2,120 ms worst case on the
  same scenario). The 570 ms snippet stall in "Heavy CRUD review" has the same shape: reads of the
  database file during a checkpoint's F_FULLFSYNC. The writer maps 256 MB of a 2.26 GB file, so
  most snippet reads are preads; whether mapped reads avoid the wait is unmeasured.
- COVERAGE STAMP (2026-10-08, found by the benchmark on M4 Pro / M4, reproduced with
  OMNI_QUANT_BASE=1): a 50,000-row slice held the store queue 317-345 ms on a fresh
  946,568-content store, and a 25,000-row one 280 ms - not the slice. 245-279 ms of it was
  `SELECT COUNT(*) FROM pending_vecs`, the per-slice identity check, which walks every leaf of a
  table of 1.5 KB blobs: O(staged), and staged is the whole index right after a big write. A slice
  now checks only its own range (the blobs it deletes are exactly the ones the range held) and the
  whole identity is checked by the slice that completes coverage, when the table is nearly empty.
  Slice hold 330 -> 57-61 ms. A stray blob still stops coverage completing
  (CoverageClaimRepairTests.testAStrayStagedBlobStopsCoverageCompletingNotAdvancing; the old
  code stopped at the first slice, the new one at the last, both short of completion).
- Tests: HeavyCrudTests (300 random ops at 3-row slices, reclaims among them, every invariant
  after each, positive control on the CSR), the partly peeled file, the reclaim gates, listMatching
  against a sort; testPatchedOnlyFoldMatchesFullRebuild at 1 and 3 bits; relocation stopped
  part-way and cut with the file left long (positive control: rows not repointed fails 1,698
  checks).
- Traps hit: `cp` over a binary that has run gets SIGKILL (137) at launch - remove it first. Two
  benches on one clone directory finish each other's work. `pgrep -f pattern` inside a loop whose
  own command line contains the pattern never ends.

## Every store is file-backed (2026-10-09, found by the benchmark's memory trace)
- AN EXACT STORE (below the one-bit threshold: a million contents on the M3 Ultra, less on smaller
  Macs) kept its bf16 rows on the heap for its whole life: no vector file, so no coverage, so every
  blob stayed staged in SQLite, and every bulk delete rewrote them. The heap copy sat beside the
  GPU base where the OS could never evict it, and the first new row doubled it (Array growth).
  The open path's scratch-first load, the row sidecar adopt and the append path now apply to every
  store whose width is a multiple of the quant group; an append past the reservation regrows the
  mapping (max of 64 MB, twice the tail, half the file) instead of falling back to the heap, and
  the tail is pushed to the file every 64 MB.
- Measured, benchmark cases back to back, two runs an arm, M3 Ultra, 946,568-content exact store:
  store_build peak delta 3.9-4.5 GB -> 1.7-1.8; under search: delete 50,000 files 11.0-11.8 s ->
  4.4-4.7, remove a folder 2.7 -> 1.3-1.4, remove every image 3.2-3.8 -> 1.3, rewrite 5,000
  4.5-4.9 -> 2.5-2.9; reclaim runs (it declined without coverage); compaction 16.5-17.3 -> 4.9-6.6 s;
  whole-process peak over what the setting allows +2.1 GB -> +0.26-0.34 GB.
- NOT THE REPRESENTATION: one bit forced on the same Mac deleted in 8.5-9.0 s against exact's
  11.0-12.6. The rest of the delete is the WAL RESTART behind the write gate (testing.md, bench-v9).
- MIGRATION PROVEN on a real exact index written by 0.15.13's own write path (`idxstat` with
  OMNI_IDXSTAT_DB on 1,988 files of a Slack export: csv, xlsx, pdf, docx, md, py, png; 117,503
  rows, 87,794 contents, every blob staged, no vector file). APFS clones, release builds:
  - Answers: digest 6f0668f27144be5a from the old build, the new build's first open (the
    migration) and its reopen, two rounds; all 299 answers byte identical (OMNI_SEARCHREAL_DUMP).
    storeaudit after: 0 failing checks. The migration is 0.78 s here: the load writes the vector
    file (store load 330 ms against the old build's 310-354), coverage clears the 87,794 staged blobs
    in 0.1 s, and the vacuum owed frees 235 MB in 0.2 s. Reopen loads in 131-140 ms.
  - Writes under search (mutbench --crud, old index vs migrated, two runs each): rewrite 600 files
    3.07-3.13 s vs 3.20-3.32; delete 1,000 files 0.93-1.14 vs 0.93-1.02; remove every image
    0.02-0.03 both; remove the folder 0.90-0.94 vs 1.02-1.08. Worst search 52-183 ms vs 25-178,
    none over 250 ms. At this size the file costs a little on rewrites and folder removal; at a
    million contents it halves every bulk write (above).
  - SIGKILL at 15 points from 0.05 s to 2.5 s (during the load, before coverage with every blob
    still staged, after coverage committed and during the vacuum, after completion): every reopen
    0 failing checks, digest 6f0668f27144be5a, dump identical.
- An unlimited headless run is not the app: `idxstat` set no memory limit, so every gate sized
  from the cap opened to physical memory and indexing 3,000 real files reached a 221 GB footprint
  in 89 s and died. It now applies the app's 1 GB headroom (5.2 GB footprint).
- Two tests assumed the old shape: PathInterningTests' stale-claim fixture now holds coverage off
  explicitly (a small store is covered at close, blobs cleared), and PathAllowCacheKeyTests opened
  a second store on an open index, which a store with rows in its locked vector file refuses.

## iCloud: index, then remove the download (issue #29, 2026-10-09)

Files not downloaded had two policies: Skip, or Download and index. The second fills the disk with
everything the user chose to keep in the cloud, and the user then has to evict by hand or let the
File Provider evict whatever it picks. The third policy reads each file through, indexes it, and
hands the download back (`IndexSettings.evictDownloaded`, Settings > iCloud, "Index, then remove
download"; PerfScript `set:dataless=evict`).

- WHICH FILES. Only one that was dataless BEFORE the indexer read it, asked at the top of
  `decode()`, before the probe: an image's header read is already a download. A file the user
  downloaded, or pinned with Keep Downloaded, is never dataless there, so it is never touched.
- WHEN. In `DecodedItem`'s deinit, on a utility queue. Release is the one point every payload agrees
  on: a long text file (`.textStream`) and a scanned PDF (`.pdfScan`) are read again by the embed
  stage after decode returns, and an eviction at decode would download them twice.
- `FileManager.evictUbiquitousItem` works from this unsandboxed app with no iCloud entitlement
  (measured from a bare CLI too: 5.4 KB read in 1.36 s, dataless again 0.6 s after evict). mtime is
  unchanged, so the reconcile's unchanged check holds and nothing re-indexes. iCloud refuses while
  the file has changes not yet uploaded; a third-party File Provider (Dropbox, OneDrive) is not an
  iCloud item, so the evict fails, is logged, and the file stays downloaded, as under read-through.
- PROVEN on a real iCloud folder (17 files, 16 dataless, one downloaded first as the control),
  through an isolated app: 16 indexed (the `.brush` is not an indexable type), every dataless one
  evicted (`evict ok` x15), the control indexed and still downloaded, and every file's flags
  identical before and after. A first attempt without `-omni.addedFolders` inherited the
  installed app's folder list from the shared preferences domain and indexed more than the test
  folder; every file it materialized was found by ctime-after-launch with an old mtime and was
  dataless again. Pass `-omni.addedFolders` on every isolated run.

## The Storage pane's count (2026-10-12, found by a macOS CPU report)

`/Library/Logs/DiagnosticReports/Omni_2026-10-12-031054_han-ms.cpu_resource.diag`: v0.15.15 used
90 s of CPU in 171 s at 03:08 while indexing what OpenClaw and a harness run were writing into
watched folders. 8 of 10 samples were `refreshIndexStats` -> `VectorStore.diskUse()`, 2 were
`indexSummary`. The stats tick runs every 1.5 s while indexing; its one consumer of `diskUse` is
Settings > Storage.

- WHAT IT DID. "Vectors still inside the database" (`pending_vecs`, the contents past the coverage
  claim) was counted by walking every row under the store queue: a dead-set lookup per row and,
  under the split, a hash insert per uncovered row. Its comment said it cost nothing. A
  `COUNT(*)` on `pending_vecs` is no way out either: it walks every leaf of a table of 1.5 KB
  blobs (see "Coverage stamp" above).
- NOW. Read off the orphan cache's live-row count per slot (`orphanLive`, already kept
  incrementally for search and the hole audit), then one pass over the slots past the claim: a
  slot with live rows is one blob under the split, its live-row count under v4. The counts are
  folded forward WITHOUT the orphan list (`foldOrphanLiveLocked`): the list merge is O(orphans),
  the bench index has 3.77M freed positions as orphans and new contents take them, so merging on
  every tick cost 40-49 ms after any write - work search does anyway at its next query. The
  touched slots wait in `orphanPendingSlots` (which the tail reclaim already used); past an eighth
  of the slots the next merge recounts the list from the counts, O(slots), no row walk. `pendingVectorUnitsForTest` keeps the old walk as
  the oracle. A row in memory never has a negative slot (every loader seats a stored -1 on the
  position it rebuilds; the row sidecar refuses to stamp one), so the old `sl < 0` branch had
  nothing to count.
- MEASURED with `mutbench --crud diskuse` (new: `diskUse()` alone, then 40 calls 50 ms apart under
  the search/browse probes) and `--crud idle` (the probes alone), fresh clones of the settled bench
  index (9.7M rows, schema 5), arms interleaved:

  | case                         | old: call alone / searches p50 | new: call alone / searches p50 |
  |------------------------------|--------------------------------|--------------------------------|
  | probes only (`idle`)         | - / 83-85 ms                   | - / 82-83 ms                   |
  | at rest                      | 269-462 ms / 277-463 ms        | 0.30-0.33 ms / 77-85 ms        |
  | 5,000 files re-written       | 264-466 ms / 274-475 ms        | 0.30-0.33 ms / 74-79 ms        |
  | 5,000 / 50,000 files added   | 311-314 ms / 288-298 ms        | 0.33 ms / 71-77 ms             |

  Old: every one of 40 calls put a search over 250 ms, worst 1.4 s. New: the breakdown is
  identical to the byte, and the count equals the walk on every run. The one search over 250 ms
  per new run is the oracle's walk at the end of the op, not the breakdown.
- THE TAIL could not be made non-empty on this clone: 6.2M contents over 9.98M positions leaves
  3.77M freed positions below the claim, and new contents take those first (with
  OMNI_VEC_COVERAGE=0 too). The pass over it, same code shape, `-O`: 0.38 ms per million slots,
  4.0 ms for a 10M-slot index with nothing covered.
- `PendingVectorCountTests`: exact counts by hand for a content two files share past the claim
  (3 under the split, 4 under v4, 2 after one file is deleted), and 400 random writes per layout
  with coverage one small slice at a time. Positive controls: counting rows instead of contents,
  ignoring the claim, and skipping the fold each fail it. CONTENT KEYS ARE HEX:
  `hexToBytes("k12")` is empty, so a non-hex `chunkKey` never shares - which is why
  `OrphanCacheEquivalenceTests` (keys `k\(sd)`) never had a shared content until now.
- `indexSummary`, the other 2 samples: "The stats tick's folder counts" below.

## The stats tick's folder counts (2026-10-12, the same CPU report)

The other 2 of the 10 samples: `indexSummary`, whose per-folder file counts (the sidebar's numbers)
were `filesUnder` plus a pass over every file id, per watched folder, every 1.5 s while indexing.

- NOW kept like the other aggregates. `fileChunkInc`/`fileChunkDec` log a file whose liveness
  flips (0 -> 1, 1 -> 0) once counts exist; the next ask applies only those files, through
  `PathTable.FolderMatch` - `filesUnder`'s decision with the per-directory half kept and extended
  as directories are added (the table only appends them). Rebuilt whole when the folder list
  changes and after `resetAggregatesLocked`, which every path that renumbers file ids calls,
  including the one bulk load that defers the aggregates (the sidecar adopt). The flip log is
  capped at an eighth of the files; past it the counts are dropped and rebuilt on the next ask.
  `fileCounts(underFolders:)` keeps the full pass and is the oracle.
- MEASURED with `mutbench --crud stats` (new: each tick call alone, a tick after n new files, then
  40 ticks under the probes, n new files before each), fresh clones of the settled bench index,
  the index's own 19 top-level folders, old = HEAD, arms interleaved, two rounds:

  | (OMNI_IDLE_FOLD=0 OMNI_VEC_COVERAGE=0) | old            | new              |
  |----------------------------------------|----------------|------------------|
  | indexSummary                           | 243-256 ms     | 0.01 ms (first ask 282-305) |
  | diskUse                                | 428-488 ms     | 0.31-0.35 ms     |
  | diskUse after a write                  | -              | 0.47-0.50 ms     |
  | whole tick                             | 693-743 ms     | 0.44-0.49 ms     |
  | whole tick after 64 new files          | 725-739 ms     | 0.70-0.91 ms     |
  | filesUnder (search folder filter)      | 13.3-14.0 ms   | 13.6-14.1 ms     |

  With the background loops on, ticks under the probes: 821-822 ms old, 0.9-1.0 ms new (max
  2.2), and 80-82 of ~170 searches over 250 ms old, 0-2 new. The folder counts matched the full
  pass in every run.
- THE ALONE TIMINGS NEED THE LOOPS OFF. With idle fold and coverage on, every call in the alone
  phase read ~100 ms p50 in both arms - `residentSearchMemory`, which reads capacities and is
  O(1), included - and the floor moved from run to run: the store's own maintenance holding the
  queue after open. `sample` could not attach to mutbench from the agent's shell (it reports the
  process gone), so which loop it is was found by turning them off, not by a profile.
- SEARCH UNCHANGED. `filesUnder` compiled alone, old and new, -O, 2.7M files over 280k
  directories: 8.1-8.5 vs 8.4-8.7 ms (string), 3.1-3.2 ms both (bytes). `mutbench --stream`
  (the long-text catch-up's write pattern, 384,000 rows, the orphan merge under every search):
  p50 103 / 103 ms old, 107 / 103 new, p99 267-343 vs 270-299, 6-8 searches over 250 ms either way.
  searchreal on the clone: 134b9ff183fd2f29 both, p50 5.6-6.2 ms old, 5.7 new.
- TESTS. `FolderCountTests`: counts by hand (a folder that is also a file, a name starting with a
  combining mark directly in a folder, a re-index, a folder delete), 500 random writes per layout
  against the full pass with a changing folder list, deletes, folder deletes, collects, reopens and
  in-session wipes, and `FolderMatch.contains` against `filesUnder` for both semantics.
  `OrphanCacheEquivalenceTests` folds without merging between writes, and once with a pending cap
  of 4 to drive the recount. Positive controls, each failing the suite: no log on a death, the
  folder-is-a-file case dropped, the combining-mark case dropped, no drop on reset (caught only
  once the random test wiped in-session: reopens alone never reset a store holding counts), the
  fold not parking its slots, the overflow recount skipped. A drop at the settle was proven
  redundant (its one caller resets first) and removed.

## An agent's MCP audit, and what it did to a real index (2026-10-13)

An agent auditing the MCP server (against 0.15.15, the installed build) left the owner's sources as
one `/Users/hanxiao` root and 180,911 `.openclaw` files out of the index. Its report
(`jina-dataroom-harness/runs/300f513b8f18/work/REPORT.md`), checked claim by claim:

- REAL, the chain that cost the rows. `add_source "/"` was accepted and became the only crawl root;
  the next `add_source "~"` was recorded but reported as a failure ("already covered"); removing `/`
  promoted `~` to root; with home as the root the default hidden-name rule applied to the
  `.openclaw` the owner had added by name, and a pause/resume pruned it. Fixed three ways: the API
  refuses the disk root, system folders and the home folder (`tooBroadToIndex`; the sidebar does
  not, a person is choosing); an added folder is an ignore FLOOR like a root (`OmniIgnore.kept`),
  so a broader root's rules never exclude it; and an add inside an indexed folder answers "already
  indexed as part of X; nothing new to index" instead of "now indexing X".
- REAL, and what made the repair expensive. Removing a parent deleted every row under it, its
  promoted children's included, then crawled and embedded them again from nothing.
  `dropRemovedFolder` keeps the rows of folders still indexed beneath it (sliced `deletePaths`)
  and only the parent's own files go. Measured on an isolated instance: `indexed_at` of the
  children identical before and after, the parent-only folder gone, an un-added hidden folder
  still excluded (the control). `deleteUnderFolder` refuses "/", so removing `/` had deleted
  nothing - which is why the agent saw coverage intact right after.
- REAL: DNS rebinding. Local scope accepted any Host and Origin; `Host: evil.test` with
  `Origin: http://evil.test` got the full source list. Router refuses a non-loopback Host or
  Origin in local scope (403); agents and curl send neither. The CLI socket is exempt.
- HALF: "listening on every interface". Non-loopback connections were dropped in accept(), so no
  data left the Mac (curl from the LAN address: reset), but the port answered a TCP handshake.
  The listener now requires the loopback interface: refused from the LAN.
- REAL: initialize echoed any version ("bogus", "2099-01-01"). It answers one of 2025-11-25,
  2025-06-18, 2025-03-26, 2024-11-05, and a bad MCP-Protocol-Version header is a 400.
- REAL: unknown arguments (`topK`) were ignored. Refused with the tool's argument list, and every
  schema says `additionalProperties: false`.
- REAL, small: file_status said "NOT indexed" for a folder, a URL and a missing file alike; it now
  says which. And `up_to_date` compared mtimes for exact equality while the crawl and Foundation
  compute them differently, so unchanged files read STALE; it uses the indexer's 1 ms tolerance.
- FALSE: "new files under a source are never indexed". A new file in ~/Documents on the live app
  was indexed within 5 s. During the audit the agent's own changes had a full home re-scan
  running, which file events wait behind.
- NOT OURS: the harness's cached tool list (no `ocr`, no titles) and its exposure of
  `remove_source` as a direct tool.
- LEFT AS IS: no SSE progress (the spec allows JSON), no rate limit on a loopback-only server,
  `top_k` clamped to its maximum rather than refused.

## Reuse debt (2026-10-14, found by killing the 0.17 upgrade)

A write the free list places on a covered position keeps its blob until a sync makes the file's new
bytes durable; `unsyncedReuse` remembers that debt and the next stamp or `close()` settles it. That
set lived in memory only. Killed inside the window (SIGTERM is as abrupt as SIGKILL for this app),
the blob stayed beside its covered position for good: `storeaudit` failed "coverage covers 3186 rows
but 3183 have no blob" on every later open, and - the real harm - the identity the slice completing
coverage proves (`COUNT(pending_vecs) == staged - cleared`) could never hold again, so coverage
never completed and every row past it kept its blob. Seen on the eval tree after the upgrade's
enrichment rewrote files and the app was stopped 3 s after its pass.

- Each reuse records its position in `vec_reuse_debt`, in the transaction that places it; settling
  syncs those pages and drops exactly those blobs, and empties the table. The settle used to drop
  every blob at a covered position (a join over the whole covered range): now only the recorded
  ones, which is both safer and proportional to the debt.
- The open settles a killed session's debts: the by-slot loader records a covered position whose
  surviving blob equals the file's bytes; the sidecar adopt reads `vec_reuse_debt` (empty on every
  healthy open: 0.1 ms on the 9.7M-chunk bench clone).
- A debt an older build left has no record. It is found where it does harm: when the completing
  slice's identity fails, pending_vecs is nearly empty, so it is read whole, every covered blob that
  agrees with the file is settled, and the next stamp completes. If any covered blob disagrees with
  the file, nothing is touched (that blob may be the only right copy).

Rejected on the way, measured: scanning the covered range at every open (2.7 s added to a 4.9 s open
on the bench clone, 5-8 s cold whichever join order); a one-time background sweep on the read lane
(21-23 s once, and during it mutbench's browse p50 went 0.4 -> 75 ms with a 4.0 s stall). After the
fix, mutbench `--crud update` old vs new: open 4.8-4.9 s, op 8.38-8.42 s, search p50 7.8-8.9 ms, browse
0.4 ms, audit clean, both. Tests: FreeListTests - a kill then a reopen through each loader, and an
older build's debt settled at coverage completion; each fails with its fix removed. On the real
index the upgrade damaged, an earlier form of this fix (the sweep) settled the 3 through the app and
it audited clean after a SIGKILL; the damage did not recur in 13 further attempts, so the final form
is proven by the tests, not by that index.

Two more, found by checking that each kill test ran the path it names (2026-10-14):

- THE SIDECAR ADOPT DECLINED A POWER-LOST REUSE. The power-loss test for the sidecar path used 60
  rows, so the adoption's spot check (~32 evenly spaced rows) landed on the lost position, rejected
  the sidecar, and the by-slot loader - which writes the blob back - ran instead. At 400 rows the
  sidecar is adopted, and its own handling was wrong: a recorded debt whose blob disagreed made it
  decline, the settle then emptied `vec_reuse_debt`, and the index opened on the position's OLD
  vector (the test's query returned `/a/f196.txt`; audit "coverage covers 400 rows but 399 have no
  blob"), with nothing left to explain the blob to a later by-slot open, which would refuse the
  index. A recorded position is now written back there too. The test asserts which loader ran.
- A QUIT LEFT THE SCAN REPLICA STALE AT EVERY REUSED POSITION. close() deletes the replica when the
  base was patched, but the app quits with `_exit` and never calls it; the adoption checksum samples
  ~512 rows, so the next launch adopted codes for the files that used to be at reused positions.
  4,000 rows, a replica, 40 reuses off the checksum's stride, a kill: 7 of 40 reused files found by
  their own vectors. Deleting the replica at the first reuse would cost every launch after an edit
  the base rebuild, so `quant_patched` records each such position in the transaction that writes
  it (only while a replica exists and covers it), and the adoption hands the list back to
  `patchedSlots`, which scores those rows exactly until the next fold; a fold that took them in
  writes a fresh replica, and the table is emptied only when the file is replaced or deleted (the
  old file goes first when it has records, so an exit mid-write leaves none, never a stale one):
  40 of 40. mutbench `--crud update`, HEAD vs this, interleaved: open 6.3/6.5 and 4.9/4.9 s, op
  12.13/12.45 and 8.37/8.49 s, browse 0.4-0.5 ms, audit clean; sampled mid-op the table held 2,254
  positions (the positive control), and the clean close emptied it.

## The soundtrack read that never returned (0.17.0, 2026-10-16)

Han's Omni 0.17.0 reached ~54 GB on one Mac. On this one, `vmmap` of the installed app: footprint
37.2 GB, of it 31.2 GB in `caulk::realtime_safe_resource` (292,745 regions, nothing live), with one
thread at 100% CPU in enrichMedia -> extraChunks -> `AVAudioFile.read` and the zone still growing.
0.17.0 is the first version to read videos' soundtracks, so every video's audio track now goes
through AudioToolbox.

- THE TRIGGER IS ONE LARGE READ OF ONE KIND OF TRACK. The file was an iPhone screen recording whose
  AAC track is silence: 1,010 packets of at most 6 bytes, 23.4 s. `AudioSegmentReader` asked for up
  to 60 s per `read(into:frameCount:)`. One request of 1,000,000 frames decodes it; one of
  1,032,233 (the length minus one) or more never returns, and the zone grows 4.3 GB in 6 s, 6.4 GB
  in 15 s, inside `ACSpanningInputBuffer::checkRelocateClientPacketDescriptions` ->
  `rt_allocate`. 65,536 frames per call decode it in 8 ms; so do 4,096 and 441,000. Shortened
  passthrough copies (0.2, 1 and 3 s) and a 25 s silent AAC written by AVAudioFile do not hang at
  any size: it is this track's layout, not silence or packet size alone. AVAssetReader reads it in
  76 ms. A per-file scan of the 598-file real-media set with 0.17.0's reader grew the zone to ~33 GB.
- FIX: `readFrames = 65_536` per call. Sequential reads return the bytes one larger read returns;
  AudioReadBoundTests compares every segment of a 70 s stereo file read at 2,646,000 and at 65,536
  frames, and they are equal. Decoding 5.8 h of real audio (6 files), interleaved twice: 5.36 / 5.44
  s at 60 s per call, 5.36 / 5.39 s at 65,536. The buffer is 0.5 MB for stereo where it was 21 MB.
- Found by review on the way, not separately measured: a long file waiting for its next turn kept
  its decode-time readers (a video's soundtrack reader is never read by a later turn, which opens
  its own; a recording's first reader and first minute of mel are read only by the first turn).
  `parkForNextTurn` drops them. The consumer, each turn, each enrichment candidate, each screen-text
  job and each identifier-backfill file now run in their own autorelease pool: each of those loops
  lived inside one long call that drained only at its end.
- PROOF ON REAL MEDIA. The same 598 files (`omni-verify coverage`, which now applies the app's 1 GB
  headroom - without it MLX's buffer cache alone passed 65 GB within a minute): 556 embedded, pass
  413 s, footprint 3.3-5.0 GB throughout, the realtime-safe zone 48 KB at every sample; both screen
  recordings that hung indexed with frames and soundtrack.

## The deleted tree that stopped every Task (0.17.2, 2026-10-17)

Han's Omni 0.17.2, up 12.5 h: 100% CPU, 13.7 GB, and its MCP endpoint accepted connections and
never answered `initialize` (an agent waited 20 s). A 74,120-file tree under a root had been
deleted. `sample` of the installed app:

- THE STORE QUEUE was in Indexer.removeVanished -> deleteUnderFolder -> deleteUnderFolderLocked,
  3,405 of 3,503 samples on one line: the victim scan, `Hasher._hash` under it. A folder delete
  runs the folder's files through deleteFilesInSlices and then one transaction "over what is
  left", and that transaction found its rows by walking EVERY row of the index and hashing each
  against the tombstones - which the slices just before it had left. About 370 ms per call on
  9.7M rows, to find nothing.
- ONE CALL PER DIRECTORY. `rm -rf` goes depth first, so a watcher callback names the deepest
  directories while their parents are still there; classifyVanished folds a path into an ancestor
  only when that ancestor is in the same batch, so each leaf directory was its own folder delete.
- ALL 32 SWIFT CONCURRENCY THREADS were blocked in removeVanished (32 = this Mac's cores: the
  user-initiated pool was full). AppModel.removeVanishedNow started a detached task per watcher
  callback, and each blocked on the write gate behind the one that held the queue. HTTPServer
  runs every request as a Task, so no request could start: the MCP server was alive and could not
  answer anything. It drained on its own within 40 minutes of the sample.

Fixes:
- THE LAST TRANSACTION READS THE FOLDER'S FILES' ROW WINDOWS (`folderVictimsLocked`, through the
  same proven windows deletePaths uses), not every row. The walk it replaced is kept as the
  reference in `folderVictimsForTest`, and HeavyCrudTests compares the two after every step of its
  random walk (tombstones standing, reopens, reclaims, peels); handing the windowed form half the
  folder's ids fails it 386 times.
- REMOVALS RUN ONE AT A TIME ON THEIR OWN DISPATCH QUEUE (`omni.removals`), never on the
  concurrency pool. Callbacks that arrive while one runs are merged and taken by the next, which
  also gives classifyVanished the tree's parents to fold the leaves into.
- classifyVanished looks up stored state for the topmost paths only; it looked up every gone path
  in one queue hold, a SQL lookup each, to keep a handful of them.

Measured:
- `mutbench --crud delfolders 100` (new: 100 leaf folders under the largest folder, one
  deleteUnderFolder each, as removeVanished ran them), cold clones of the settled bench index
  (9.7M rows, 2.68M files), interleaved twice. 0.17.2: 373.5 / 383.8 ms a folder (p50), 38.0 /
  42.6 s for 534 files, searches meanwhile p50 274 / 283 ms with 97 of ~135 over 250 ms. Now:
  10.2 / 10.2 ms a folder, 4.8 s, searches p50 89 / 108 ms with 1 over 250 ms (a cold clone's
  vector gather is ~75 ms of every search, deletes or not). The last transaction's laps: files
  under 3 ms, victims 1 ms.
- In the app, both builds isolated (`-omni.dbDir` on a clone of the same bench index, a 6,200-file
  root beside its 9.7M rows), MCP `initialize` every 100 ms while a 1,000-directory, 6,000-file
  tree is deleted one leaf directory at a time, 20 ms apart (a cleanup loop; 27.6-28.0 s), then
  `rm -rf` of what is left. Interleaved, two runs each. 0.17.2: `initialize` timed out at 10 s 3
  times in each run and took over 1 s 7 times; the tree left the index 30.5 / 32.6 s after the
  last directory went. Now: `initialize` max 2 ms in both (304 / 306 probes); the tree left 1.3 /
  1.3 s after. Both leave 0 of the tree's files and all 200 kept ones. One `rm -rf` of the whole
  tree (0.4 s), this build only: gone 2.0 s after, `initialize` max 2 ms.
- NOT CHANGED: the serving handlers call the store synchronously inside their Tasks, so N
  requests waiting on a long store hold block N pool threads. With removals off the pool and
  every bulk write sliced to ~100 ms, a client would need tens of concurrent requests to fill
  the pool; nothing has been seen to do that.

## Exclusions, the served mask, and iWork text (2026-10-20)

Three things found by reading the code against the FAQ and against real files, fixed together.

- `-in:` AND `-ext:` WERE PARSED AND DROPPED. `applyParsedQuery` ignored the minus on both, so
  `-in:~/Library` - the FAQ's own example of an exclusion - scoped the search TO ~/Library, and
  `-ext:pdf` meant `ext:pdf`. They are path clauses now (`SearchFilter.excludeFolders`,
  `excludeExts`), byte-prefix and extension tests like `in:`/`ext:`, on every route.
  `excludeFolders` used to be resolved into the `-tag:` deny set, a String per excluded file: fine
  for the served surfaces' clipboard folder, a few hundred MB for `-in:~/Library`. Four routes kept
  their own copy of "is this filter path-filtered"; they ask `hasPathClause` now.
  `ExclusionFilterTests` covers host, GPU, select-mask and 1-bit routes; its crowding test (5,000
  excluded near-duplicates of the query) is the one that fails when a route skips the clause in
  candidate selection - the final per-hit check hides excluded files either way, so the symptom of
  a missing mask is the ANSWER missing, not an excluded file shown. Negative control run.
- THE SERVED SEARCH PAID THE CLAUSE PER CANDIDATE. Moving the clipboard exclusion off the path set
  cost served search +0.15 ms p50 (4.4 -> 4.5-4.6 ms, four interleaved rounds, fresh clones of the
  9.7M-row bench index): the per-candidate re-check after the GPU selection (`CompiledPathFilter`)
  compared directory bytes for up to 8,192 candidates, where the old empty deny set cost nothing.
  The GPU route already builds a per-file table for the filter and caches it; its host copy is now
  cached beside it (one Bool per file) and the re-check reads it. After: 4.3/4.4/4.4/4.5 ms against
  4.3/4.4/4.4/4.4 ms, digests identical (`134b9ff183fd2f29` plain, `a5d92396d17c86a6` served).
  `searchreal` prints the served arms with their own digests now. A new exclusion costs one table
  build on first use (`-in:Documents` 20-24 ms, `-ext:md` 28-31 ms on the bench index), then
  4.4-4.5 ms p50 like any search.
- `.pages` WAS LISTED AND NEVER READ. It went to `NSAttributedString`, which has no iWork importer:
  "The file isn't in the correct format" for every file, so every Pages document was indexed with
  no text. `IWorkText` reads the archive: zip directory, stored or DEFLATE entries (Compression),
  Snappy, and a protobuf walk for the TSWP storage messages (types 2001/2005), body first. No
  package. `.key` (Keynote) goes the same way. On this Mac: the three real Pages files give 16,257
  characters each (16,252 in the storages), the one Keynote file 2,332, ~1.5 ms each. The other 27
  `.key` files here are PEM private keys; they are not archives, extract as empty, and nothing of
  them reaches the index. `omni-verify extract <file>...` prints what the extractor reads.
- Photos rows are dated by `modificationDate`, so an old photo edited last week files under last
  week. The same field drives change detection and near-duplicate stacking, so the fix is a capture
  date of its own - a column, which goes into the one metadata migration rather than a migration
  of its own.

## Served search under load (2026-10-20, Tools/agenteval)

Found by the agent eval's `load` mode against an isolated instance on the eval testbed. Before:
8 keep-alive clients 37.0 searches/s (p50 213 ms), 32 clients 40.9/s (p50 779 ms), 64 clients
40.4/s (p50 1,580 ms) with `initialize` refused; a single search 36.9 ms p50. After: 270.6/s
(p50 27, p99 82 ms), 295.6/s (p50 108, p99 147), 296.2/s (p50 215, p99 257), a single search
9.1 ms p50; a 5-minute soak at 32 clients ran 82,724 searches, 0 errors, `initialize` <= 1.6 ms,
phys_footprint flat at 3.11 GB from 30 s on. Ranking identical (0 rank changes over 125 queries).
Three causes, each found by sampling, not guessed:

- TCC ON THE MAIN ACTOR, TWICE PER SEARCH. The search tool awaits a sources snapshot (the "still
  indexing" note), built on the main actor, which asked `PHPhotoLibrary.authorizationStatus` twice -
  each a synchronous XPC round trip to tccd. 64 concurrent searches queued 128 of them; every
  response waited for the queue. `PhotoLibrary.authorization` is cached for 2 s now (a request from
  the app drops it), and the search path reads a snapshot at most a second old without waiting for
  the main actor at all (`RecentSnapshot`); `list_sources` still takes a fresh one.
- THE SIDEBAR REDREW FOR EVERY AGENT QUERY. Each served search inserted its query into the
  sidebar's history (`searchHistory`, observed), one main-actor hop each: at 150 searches/s the
  history list re-diffed continuously, 39% of main-thread samples, and every other main-actor hop
  queued behind it. Served queries now reach the history in batches twice a second
  (`PendingServedSearches`), one list update for the lot. (Every 2 s since 2026-10-26: with the
  history kept forever each update's diff grows with the square of the sidebar's rows; ui.md,
  "Renders per step".)
- BLOCKING WORK ON THE COOPERATIVE POOL. Every adapter called the store and the GPU synchronously
  inside the request's Task. `ServedWork`, an OperationQueue four wide, now runs all of it (MCP
  tools, REST adapters, the linked-Mac responder, which used a global queue); a waiting request
  holds no thread.
- At the 64-connection cap a new connection evicts the longest-idle kept-alive one instead of being
  reset on every attempt (9,742 resets in 20 s with a 65th client).
- THE FIRST LOAD NUMBERS WERE THE HARNESS. With `urllib` the client stalled 10-20 s at a time with
  no socket open to the server - it consults SystemConfiguration for proxies per request and opens a
  connection per request - which read exactly like the server pausing; the server's own log showed
  0 ms requests separated by 18 s gaps. The harness keeps one HTTP connection per thread now, as MCP
  clients do. Same lesson as the positive controls: check the instrument before the subject.

THE SAME LOAD AGAINST 0.19.5, 2026-10-26 (the release app copied and isolated the same way, the new
build with the 2 s history batch, interleaved, after a 5 s warm-up): 8 clients 379/s (p99 64 ms) for
the release against 538 and 483/s (p99 32, 60) for the new build; 32 clients 412 and 510/s (p99 716,
140) against 484 and 544/s (p99 188, 104). From a cold launch both are level: 417-455/s in the first
10 s, 532-552/s after. One release run served 3 searches a second for 20 s (p50 2.6 s) and was not
seen again in seven launches; nothing in its log explains it.
- "Application performed a reentrant operation in its NSTableView delegate. This warning will become
  an assert in the future." Logged about once per served batch when an agent repeats searches (each
  repeat moves its History row to the top), in 0.19.5 and now alike. Caught with lldb on NSLog: SwiftUI's
  sidebar List (`OutlineListCoordinator.diffRows`) calls `NSTableView endUpdates`, and AppKit's row
  height cache re-enters itself while resizing the table (`NSTableRowHeightData _cacheRowSpansInRange`
  -> `NSTableView _updateTableViewSize` -> `_cacheRowSpansInRange`). No Omni frame in the stack, no
  delegate of ours: SwiftUI's List and AppKit between themselves. Recorded; if the assert ever ships it
  is the List that has to go, not a line of ours.

## Passages: the text a hit matched (2026-10-20)

Only a chunk's first 220 characters are stored, so a result row showed the top of its chunk, and
`search`'s `max_snippet` (up to 2,000) and `search_inline`'s (up to 4,000) returned at most those
220. `Indexer.recoverChunkText` recovers a chunk's exact text from its file - re-extract, re-cut,
match the stored chunk KEY (a digest of the text and its cutter) - so a changed file yields nothing
rather than another version's text; both cutters are tried, and a long PDF's turns are reproduced
with windows that start on a turn's first page or end on its last. `PassageWindow` cuts the chunk
into windows of the width shown and the model picks the one closest to the query.

- Recovery: 98% of text hits on the eval testbed (4.7 of 4.8 per search); every chunk in the test
  fixtures, including a 40-page PDF indexed in turns (`PassageRecoveryTests`).
- COST, like for like (one instance, the search warmed by a discarded pass first, `probe` with and
  without `max_snippet: 0`): 7.8 ms p50 / 9.1 p90 without passages; 14.5 / 45.2 with them on queries
  never seen (their windows cold); 7.5 / 9.1 on the same queries again; 7.9 / 9.1 without, after.
  An earlier "21 ms against 9" ran the passages arm first, so it alone paid for the cold search.
  Recovery is ~1 ms of it on the testbed (mean 1.1 ms cold); the rest is the window forward.
- WHERE THE FORWARD GOES (`omni-verify winbench <model> <tree>`: real prose cut at 200, p50 of 15):
  ~3.3 ms a forward whatever the count, then ~1 ms a window (1: 4.3 ms, 8: 9.0, 16: 15.3, 48: 55.7);
  tokenizing is 0.1 ms a window. Two rounds are two fixed costs, which is the p50 cold delta; the
  p90 is the calls with 20-30 windows and the padding a CJK window brings into a batch (a batch
  pads to its longest). A compiled whole forward for batches, as queries have, was measured at the
  floor it could reach: 2.95 ms for one window against 4.2-4.4 eager, ~1.3 ms a forward, ~2.6 ms of
  the 6.7 - for a graph per (batch, length) shape and a rounding-level drift to prove. Not done.
- WHAT IT BUYS, measured with real agents (Tools/agenteval `agent`, the CLI's default model, all 125
  eval queries, one run per build): success 93.6% both, place 92.8% both; tool calls 2.42 -> 2.21,
  input tokens 30,748 -> 29,119, output 481 -> 409, cost $0.0585 -> $0.0546, 8.4 -> 7.6 s a query.
  Paired: 26 queries needed fewer calls, 10 more, 89 the same (sign test p = 0.011).
- The result rows take the same passage (cached per query; a live refresh re-applies it). Filled
  600 ms after the results stop changing, on the low GPU lane in forwards of 16 windows, stopping
  when a newer result set lands: at 200 ms it fired between words and cost +4-10% main-thread CPU
  over a typing run; at 600 ms typing is at parity (main CPU 7,947/7,882 vs 7,982/7,848 ms, search
  to results p50 28.8/29.6 vs 28.5/31.4 ms, the same stalls).
- Linked Macs' hits keep their stored snippets: the remote Mac would have to recover them.
- AT REAL SCALE IT IS NOT FAST, AND NOT ALWAYS RIGHT (2026-10-20, found after shipping to main; not
  released). Everything above was measured on the 226-file testbed, where recovery is ~1 ms.
  `omni-verify passreal <model> <bench-index clone>`, 15 queries, top 10 text hits: recovery cold
  p50 73 ms (max 243), windows 60-120 a search, p50 97 ms (max 201) - ~170 ms a cold served search
  against ~8 without, and GPU-bound, so throughput under agent load would not hold either. Recovered
  101/150; of the 49 misses only 10 were files changed or gone since the clone was taken.
  `omni-verify recovercheck <model> <scratch> <files>` indexes the files fresh with the current code
  and recovers every chunk as one hit would. Three real bugs:
  - a text file past 2 MB with long lines: 12/42 (a 5.7 MB agent log, lines up to 178,000
    characters) - the window is 16 chunks' worth from the START of the hit's line, and a line can be
    longer than that;
  - the last chunk of a file: missed in both small .jsonl files (40/41, 46/47, each miss the final
    chunk);
  - long PDFs: 44/48 and 40/41 (pages 27, 29, 60, 111, 118), and past 60 pages there is no fallback.
  All three are fixed below, and the cost with them.

## Passages at real scale: found by their opening, within a budget (2026-10-21)

- RECOVERY FINDS A CHUNK BY ITS SNIPPET. The snippet is the chunk's first 220 characters with runs of
  newlines and tabs read as one space, so where it starts in the file is found exactly
  (`Indexer.anchorStarts`, every occurrence, each distinct stretch cut once), and a content-defined
  cut from there makes the chunk again. What the start does not decide is an end where the indexer's
  text stopped - a PDF turn on a page, the 2 MB cut, the file's end, the extractor's trimmed end for
  an index from before files past 64 KB streamed - and those ends are tried beside the content cut.
  The cutter is called directly on such a window: `chunk` returns a text that fits one chunk whole,
  and the indexer's text ran on past it (a PDF's 1,223-byte remainder came back as one piece where
  the document's cut made 1,174 + 49). `chunkAnchors` reads key, snippet and locator in one query;
  `chunkKeys` is its projection. Real files, indexed fresh and every chunk recovered alone
  (`recovercheck`): 1,643/1,643 text chunks over 70 files of 13 kinds plus the five that failed,
  against 72% before. OCR text of a scanned page cannot be recovered (Vision made it); the served
  search and the rows only ask for text files. Tests pin each case, each failing on the old code:
  a streamed file's first and last chunks, chunks inside 125 KB lines (.jsonl under the cut and
  .txt read to its end), a 150-page sparse PDF in turns and in one pass, Latin-1 and CRLF files.
- THE 2 MB CUT DECODED THE WHOLE LAST WINDOW AS LATIN-1. A long log, .json or .jsonl keeps its first
  2 MB; the stream treated the cut as the file's end, so a character split there failed UTF-8 and the
  whole 1.9 MB window became mojibake - every non-ASCII chunk past 64 KB of an agent's log (a real
  9.3 MB .jsonl: 239 of 1,021 chunks). `decodeTextWindow(final:)` now means the end of the file. The
  content key of text under the cut gains `|u8`, so a file's old rows are not copied back to it by
  its own content key, and `text_cut_utf8` - set when a full pass completes, like the long-text
  policy - makes an index from before read its long data files once (vectors reused per unchanged
  chunk). On this Mac's three folders: 30 long data files read again, 1 of them re-embedded.
  TextStreamTests pins both, with a negative control for each.
- EMBEDDING IS COMPUTE-BOUND, SO PASSAGES GET A BUDGET. The same text in windows of 200, 800 or 1,800
  characters takes the same time (`winbench`: 42, 43, 35-40 ms), ~4.4 ms per 1,000 characters here;
  tiling all ten results of a real search was 197 ms p50 (`passreal` on a fresh index of 7,048 real
  documents) and would be ten times that on a small Mac's GPU. Packing, length-sorted batches and
  late interaction all embed the same characters. So `PassageRecovery.passages` - the one path the
  served search and the result rows share - goes in rank order within `servedBudgetMs` (30) of this
  Mac's measured rate, the first result always, windows embedded before free; past
  `maxInFlight` (2) served requests at once a request keeps its stored snippets, so a burst of agents
  keeps the throughput it had before passages. At real scale: cold p50 17 ms, p90 47, max 82, against
  202 / 292 / 293 unbudgeted. Served load on the testbed, against the build before, interleaved
  twice: 8 clients 217-235 vs 205-223/s, 32: 246-258 vs 248-262, 64: 257-258 vs 253-262.
- WHAT AGENTS LOSE: NOTHING MEASURABLE. `agenteval agent` (125 find-the-file) and `--qa` (24 content
  questions), one run per arm, paired sign tests against passages for every result at 200 chars:
  top result only - calls p = 0.36 / 0.73, success equal; the 30 ms budget - p = 0.39 / 1.0, success
  equal; 500 characters - calls p = 0.86 / 0.75, success 0.896 vs 0.920, more input tokens on 81 of
  125 queries against 41 (p < 0.001). The default stays 200; the budget ships.
- REJECTED: THE BEST WINDOW AS A RANKING SIGNAL. The top K reordered by a z-scored mix of their score
  and their best window's cosine (the training-free local-global fusion of arXiv 2610.13277), on the
  testbed's 440 queries (125 labeled + 315 generated): K 10 at 0.5 MRR 0.889 -> 0.847, K 3 at 0.5
  0.886, K 10 at 0.25 0.886; on the real-scale bed, K 3 at 0.5, 0.790 -> 0.777. A chunk's own vector
  ranks files better than its best window does. And within the budget only the top few have windows.
- A REAL-SCALE YARDSTICK. `omni-verify eval ... --distractors ~/Documents,~/Downloads,~/Desktop`
  indexes the testbed beside a person's real documents and logs (media and code excluded there; the
  index stays on the Mac), and `--queries Tools/eval/queries-generated.json` adds 315 known-item
  queries written from the testbed's synthetic content (three per file, a third in another language)
  and 40 for things not on the bed at all. Testbed: MRR 0.889 over 440, R@1 0.83, and a query whose
  answer is absent tops out at p50 0.326 / max 0.506 against p10 0.465 for one whose answer is there
  (AUC 0.983). With 7,048 real documents beside it: MRR 0.790, R@1 0.71; real logs bury the testbed's
  (gen-log MRR 0.105), and "absent" is no longer absent among real files (AUC 0.741).

## The agent surface: filters, paging, read_file (2026-10-20)

- PARITY WITH THE BOX. `search` (and REST's `filters`, through `SearchArgs`) takes `exclude_folders`,
  `exclude_ext`, `tags`, `exclude_tags` and `filename`, the box's `-in:`/`-ext:`/`tag:`/`-tag:`/
  `filename:`; and `sort: date` and `offset`. `tag_image` had pointed agents at a `tag:` qualifier
  the tool did not take.
- A PAGE IS A SLICE OF A POOL at least 30 deep: `offset` pages the same ranking with no state held,
  and the answer ends with one line - how many more, and the source folders and kinds the top 30 sit
  in (IndexAct, arXiv 2610.07960: exact counts 74.0 vs 62.0 for "there are more"). ~150 characters.
- `read_file`: the text the index read from a document, by PDF page, line or character offset, for
  formats an agent cannot open (no .docx for Claude Code) and for files past the 2 MB extraction cap,
  read by line from the mapped bytes (a 3.6 MB log's line 41,000 came back as its line 27,398 and
  "end of file" before). Indexed files only, never the clipboard history. Scans point to `ocr`.
- MEASURED ON AGENTS, and what it cost to get right:
  - First version: the tool list grew 3,300 characters (~830 tokens on every turn) and agents spent
    18 of 21 `read_file` calls trying to read recordings. Calls 2.21 -> 2.50 a query (paired sign test
    p = 0.021), success 93.6 -> 91.2%. `offset` was never used; the summary line did not cause it.
  - Descriptions cut to the bone (tools/list 16,801 -> 14,858 characters) and `read_file` labelled
    DOCUMENTS ONLY: media reads 18 -> 0, calls 2.16 (vs 2.21 at step 3, p = 0.75), success 92.8%
    (one query; the cloud-budget soundtrack query flips in every comparison). Against the build
    before any of this work: 2.42 -> 2.16 calls, same cost and tokens per solved query.
  - FINDING A FILE CANNOT SHOW WHAT READING IS FOR, so `Tools/agenteval/qa.json`: 24 questions
    answered from the files' content, graded by an answer key (the deposit in a .docx, a total on a
    scan, a value on line 41,000 of a log, ...). Build before this work: 66.7% right, 4.71 calls,
    $0.109 and 86,276 tokens per solved question. Now: 95.8%, 2.33 calls, $0.067, 38,457 tokens.
    The one miss is that log value: semantic search ranks the log first but its chunk around line
    3,845, one line diluted in 1,800 characters of near-identical readings.
- SERVED PASSAGES AT LOAD, after four rounds (`load`, 20 results of 400 characters): 40 -> 65 -> 87
  -> 97 -> 295-307 searches/s warm, 248 cold, against 296 before passages. What it took: tiling
  windows instead of half-overlapping ones, window vectors cached across queries (a window's vector
  does not depend on the query), the query vector reused from the search, chunk keys read on a reader
  connection for only the chunks asked for, every piece of a file's cut kept (the next hit in it is
  a lookup), failures remembered by key, big text files recovered from the hit's line - and,
  largest of all, hex-encoding keys without a `String(format:)` per byte: 965 keys of one notes file
  per search had been 40 ms.
- AN EXACT PHRASE, INSIDE THE FILES (2026-10-21). `search_inline` with `exact: true` reads the text of
  the indexed files its paths name (`VectorStore.indexedFiles(under:)`, the same scope resolution as
  the semantic mode; at most 400 files, in parallel) and finds the query as written: any case, any
  run of whitespace between its words (a phrase broken across a PDF's lines), the words the phrase's
  own - nothing about a language (`TextSlice.find`, beside read_file's reader and sharing its checks).
  Each place comes with its locator - Page, the file's own Line, or the character offset read_file
  reads from - and every match is counted; scans are named, not searched (their text is OCR). The
  index reads no content words, only names and identifiers, and agents quote phrases constantly;
  taking cross-document matching from a research agent cut its accuracy from 82 to 40 (arXiv
  2606.14885). With real agents, one run against the morning's budget arm: find-the-file success
  0.928 vs 0.904, calls 2.22 vs 2.17; content QA 24/24 vs 23/24, calls 2.29 vs 2.54. Agents chose it
  in 9 of 24 QA episodes (incident and invoice codes, an oven temperature) and 9 of 125 find episodes,
  every one answered.
- MCP 2026-07-28, DUAL-ERA (2026-10-21). That revision drops the handshake: each request carries its
  revision and capabilities in `_meta`, and the server MUST answer `server/discover`. A request with
  that metadata is served statelessly (`MCPAdapter.handleModern`): an unknown revision is 400 /
  -32022 with the supported list; `MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` (its
  `=?base64?...?=` form decoded) must match the body or it is 400 / -32020, so a proxy routing on a
  header cannot be made to run something else; results carry `resultType` and `serverInfo` in
  `_meta`; `tools/list` and `server/discover` carry `ttlMs` / `cacheScope` and are written with
  sorted keys (the same bytes every launch, for a client's prompt cache); `ping` is gone (404 /
  -32601). A request that opens with `initialize` is a legacy client and is served exactly as before,
  the `omni` command line among them. One tool dispatch (`callTool`) serves both. Checked against
  an isolated instance with curl, case by case, and the CLI over its socket.

## The text on scanned pages, and the metadata migration not done (2026-10-20)

- MEASURED FIRST, on this Mac's Documents, Downloads and Desktop: 1,127 of 1,612 PDFs are scans by
  the extractor's own rule (under 8 text characters a page), 1,760 pages. Vision (`ScreenText`, the
  screenshot request: accurate, no language correction) reads ~1,060 characters a page at 159 ms p50,
  355 ms max, at the index's render size. Those scans reached search only as pictures of words, and
  their codes never reached the identifier lookup.
- SO A SCAN GOES THROUGH THE SCREENSHOT TEXT PATH: the lane reads it after its page pictures are
  stored (`readScanText`: each page rendered and read, cut on its own, located "Page N"),
  `addScreenText` keeps the page pictures and adds the text chunks and identifiers in one write, and
  the enrichment adds it to scans indexed before. Three places had to learn about scans: the text
  pipeline stored a scan's pages without `withExtras` (so nothing was ever queued - found by a test
  that adds a scan after the enrichment has finished; the first tests passed only because the
  end-of-pass enrichment caught the scan), a scan past 40 pages streams in turns and is queued when
  its last turn lands (negative control run), and the enrichment candidates gained kind 2.
- THE FINGERPRINT WAS NOT TOUCHED. A screenshot's content key gains "|t1" with its text; a PDF's
  cannot, because every PDF - text or scan - shares that fingerprint and it is part of change
  detection: changing it re-indexes every PDF. And the ledger RECIPE was not touched: a new recipe
  starts the ledger over, which would read every screenshot and embed every long recording again.
  `EnrichLedger.scope` clears only "backfilled", so the next pass visits just the candidates the
  ledger has never seen.
- QUALITY on the labeled eval, rebuilt on a clone of the testbed: MRR 0.900 -> 0.904, R@1 0.85 ->
  0.86, scan/pdf/exact/screenshot tags all 1.0. The receipt now has a text row at "Page 1" beside its
  picture.
- THE METADATA MIGRATION (capture date, download source, location) IS NOT DONE, on the same
  measurements. Of ~155,000 files here: 451 carry a download source (0.3%), 40 of ~15,000 images an
  EXIF capture date (36 more than a day off the file date), 12 GPS - a forced schema migration,
  proven under chaos and kill, for that yield is the wrong trade. The real case is the Photos
  library (every edited photo is dated by its edit: PhotosSource.swift:207), which could not be
  measured here without a Photos permission prompt. When the next schema migration happens, the
  capture date rides it (one column on `files`, `FileMeta`, the date filters), not a migration of
  its own.
- APPLE'S NEWER READER WAS MEASURED AND NOT ADOPTED (2026-10-21). `RecognizeDocumentsRequest` (macOS
  26: paragraphs, tables, lists) against the `VNRecognizeTextRequest` the scan lane uses, same
  settings, on 24 pages of known text (`Tools/ocr/make_vision_pages.py`: prose, two columns, a table,
  a receipt, accented Latin, Chinese, Japanese, dense type; each clean, scanned and photographed) by
  `omni-verify visionab`: mean CER 0.104 vs 0.163, token F1 0.919 vs 0.924, p50 212 vs 137 ms. The
  CER gap is reading order on the receipt and the table; on prose, columns, accents, Chinese and
  Japanese the current reader is equal or better (0.000-0.017 against 0.000-0.035), and it is 55%
  faster. An explicit language list (the user's preferred languages) emptied the Chinese and
  Japanese pages; language correction changed nothing and cost 60% more.
- ONE FAILURE NEITHER FIXES: a clean monospace table read as invented Chinese at confidence 0.30.
  Dropping 0.30 lines was looked at and rejected: on real scans a Korean receipt reads at 0.30
  almost entirely, and correctly ("매장: 테라로시", "구매 20.00") - the filter would delete real text.

## The index that paused itself (2026-10-21, found by an agent's review)

An agent reviewing 0.18.0 dropped sentinel files into Desktop, Documents, Downloads and its own
run folder and waited 7 minutes: every one "NOT indexed (outside the indexed folders, a kind Omni
skips, or not reached yet)". Han's Omni had been up 5 hours under agent traffic. What it showed,
read without touching it (no `sample`, no debugger, no search that would enter the history):

- THE INDEX STOPPED AT 17:45. Audio and image decoding in the unified log ends at 17:45:23, the
  second `costs.json` was written (the end of a pass); after it only deletions reached the store
  (`removeVanishedNow` runs whatever the state). 0% CPU, every thread asleep.
- THE STATE WAS `.paused`: File menu "Resume Indexing" enabled, "Pause Indexing" disabled (read
  through Accessibility, by pid). Nobody had pressed Pause: no OCR run, no tool call in
  serving.log for 25 minutes either side, no thermal warning, no Low Power Mode, no hours set.
- NOTHING SAID SO. `list_sources` had no state at all, `file_status` gave one line for "outside",
  "skipped" and "waiting", and the agent concluded the files were not on the Mac.

THE CAUSE: a cancelled full pass ended `.paused` whatever had cancelled it
(`indexState = p.cancelled ? .paused : .idle`), and the restart its canceller meant to follow could
be lost. Every drain, catch-up and tag batch refuses a paused index, so it stays paused until
someone presses Resume. Three ways in, all reproduced on isolated instances (corpus of 20,000 text
files, `ab.sh` and `soak.sh` under scratch, PerfScript steps `powerhold:`, `ocrrun:`):

- A STAND-DOWN THAT LIFTS WHILE THE PASS WINDS DOWN. An OCR run, a power hold or a
  withIndexingStopped hold pauses the pass and calls startIndexing when it ends; with the pass
  still `.indexing`, that returns without doing anything, and the pass's completion then parks.
  `powerhold:hot;powerhold:none` and `ocrrun:on;ocrrun:off` back to back during the first pass:
  0.18.0 stopped at 1,307 / 1,313 of 20,000 and never resumed (sentinels 0/3 in 90 s, menu "Resume
  Indexing"); now the pass restarts at once and the sentinels are in at 36 s (the 30 s wait limit
  of a first pass, then the reconcile).
- THE PRELUDE. startIndexing's task checks for a cancel before `index()` runs, and on one set
  `.paused` by itself. The events wait limit cancels a pass to let overdue file events in; after a
  reconcile longer than the limit, the restart begins with events already overdue, and when the
  next check lands before the prelude reaches the main actor the pass is "paused", its request to
  drain never served. The request flag stayed set, and the check that would have repeated it is
  gated on that flag: off for good. This needs a busy main thread at the wrong moment. Churn soak
  (appends every 0.3 s, a file every 2 s, a deletion every 10 s, 2,500 files every 75 s, four
  agents searching), 20 minutes each: with an ordinary main thread neither build stalled (60/60
  sentinels, worst 93 s and 62 s); with it busy (`block:cpu:450` every 0.8 s) 0.18.0 parked after
  its second pass - menu "Resume Indexing", no crawl after, 44 of 56 sentinels unindexed past
  240 s and 8 still waiting at the end - exactly Han's state. This build, the same run: 60/60,
  worst 61 s, no stall, 11 passes (10 of them paused for file events), the watchdog silent.
  `Tools/agenteval/drain-soak.sh` is that soak.
- A REQUEST FLAG LEFT STANDING. `fsDrainThenResume` set as a catch-up finished, or with its cancel
  cleared by the next run's reset, also turned the wait limit off until some full pass ended.

Fixes:

- THE USER'S PAUSE IS RECORDED (`userPaused`), not inferred from a cancel. A cancelled pass parks
  only for it or for a stand-down still holding indexing (`restartOrPark`); otherwise it starts the
  next pass or runs the deferred chain. Only Resume, Update, Index and Reindex (`resumeIndexing`)
  lift it; the app's own restarts (OCR end, power, holds, chains) respect it, where before an OCR
  run ending could quietly resume a paused index.
- THE PRELUDE ENDS THROUGH `finishPass`, the one completion every pass now has, so a drain request
  that lands there is served like any other.
- THE WAIT LIMIT REPEATS a request that has no cancel behind it, and paths a cancelled reconcile
  puts back keep the time they started waiting (they had none, and sat behind the next pass).
- A WATCHDOG, armed while anything is queued, a look every 30 s. Two states it must not see on two
  looks in a row: work queued with nothing running and nothing holding it (it runs the chain), and
  a flag claiming work in flight with no launched run outstanding (`runsOutstanding`: every
  launcher counts its run before detaching and its completion uncounts it; the four launchers are
  the only places those flags are set). It clears such a flag only on that proof - clearing one
  whose run is alive would put two pipelines on one Indexer. Each logs (`index-watchdog`); neither
  should fire, and on every soak neither did. Positive control (`stall:queue:<path>`,
  `stall:flag`): the queued change was drained at the second look, and a file event stuck behind
  the orphaned flag was indexed 50 s after it was written.
- THE STATE IS REPORTED. `list_sources` leads with it ("Indexing is PAUSED in Omni: 3 file changes
  since 8:36 PM (6s ago) are not indexed or searchable yet. The user resumes it in the app (File >
  Resume Indexing)."), with `indexing_paused`, `held_by`, `waiting_changes`, `waiting_since` in the
  CLI's JSON. `search` says it only when indexing is held with changes waiting. `file_status` says
  which of outside the sources, a paused folder, queued (and why it waits), not reached by a pass
  running now, a kind Omni does not read, or skipped; a progress kept from a stopped pass reads
  "stopped at", not "indexing".

The same review's smaller points:

- `photos://all` CAME BACK AS `/photos:/all`: normalizeStorePath split every path on "/". A
  "<scheme>://" path is returned as given; file_status names a Photos source as one.
- OUT-OF-RANGE ARGUMENTS ARE REFUSED, NOT CLAMPED. `top_k: 5000` became 50, `min_score: 1.5` became
  1, and the agent read the clamped answer as the one it asked for. One check in callTool, from
  the schemas the client is given (type, minimum, maximum, enum, item type): "'top_k' must be
  between 1 and 50, got 5000". REST's top_k and min_score refuse too. tag_image's 1-25 moved from
  its description into its schema.
- `structuredContent` FOR EVERY CLIENT WAS MEASURED AND NOT TURNED ON. Claude Code (2.1.307
  here), the Claude desktop app and Codex forward `structuredContent` to the model INSTEAD of the
  text when both are present (claude-code #55677; Cursor forum 167346 ran a probe on all four).
  So it is not an addition, it replaces the answer: on the 125 eval queries the JSON is 1.75x the
  text compact and 2.21x pretty (median 3,732 / 4,724 characters against 2,131), and all 125 lose
  the lines only the text carries (what more there is, how to page). Agent A/B on the testbed, 50
  episodes each, same queries: success 0.92 -> 0.94 (one soundtrack query flipped), place 0.90 ->
  0.92, characters the tools handed the model 3,264 -> 5,269 (+61%), cost per query $0.057 ->
  $0.062 (+10%). One flip in 50 is noise; the cost is not. The command line keeps it (it asks for
  it, and pipes want JSON); `outputSchema` stays off too.

## The kernel review: embedding, towers, tagging (2026-10-22)

Every path measured on this M3 Ultra before anything changed (Nano unless named): text 85,061
tok/s at batch 8, which is ~20 TFLOPS against a ~28 TFLOPS fp32/fp16 peak (Apple GPUs before M5 run
fp16 at the fp32 rate), so text was already near what MLX's GEMMs deliver; a query 2.4 ms flat
(dispatch-bound, 0.54 ms batched); images 30.5/s with the vision tower ~80% of their GPU time and
the backbone ~20%; audio ~73 ms a clip; tagging ~1 ms an image on top of the forward it shares.

SHIPPED:

- THE VISION TOWER COMPUTES IN fp16 (`OmniVisionTower`; `WeightStore` stores vision/merger in fp16,
  so there is no converted copy and no fp32 weight cache). It was fp32 for two reasons, both gone:
  bf16 NaN in the softmax (attention is the fused SDPA kernel now, fp32-accumulating whatever its
  i/o), and Nano batched-vs-single drift to cos 0.97 - which was Nano's image rows wrapped in memory
  read past the end of its embedding table, fixed 2026-10-14 (roadmap.md), four months after the
  fp32 decision. Precision A/B, all arms in one process, interleaved (`towerab`, retired):

      Small, 46 images     full ms   vs fp32 min/mean     fixture   MLX peak
      fp32 (shipped)        4334     1 / 1                0.99934   8190 MB
      bf16                  4338     0.99654 / 0.99880    0.99010   4995
      fp16 matmuls, fp32    4170     0.99952 / 0.99981    0.99840   6516
        residual
      fp16                  4071     0.99943 / 0.99979    0.99839   6263

  fp16, not bf16: three more mantissa bits. Retrieval eval (125 queries, Nano, each arm's own fresh
  index): MRR base 0.900, fp16 0.904, bf16 0.904 - every difference a single near-tie query. COCO-150
  tags (`tageval`, workspace rebuilt from the study's seed): base mAP 0.644 -> 0.649, with crops
  0.692 -> 0.699. Adversarial images (flat white/black, full-range noise, 1 px checkerboards,
  saturated stripes, a 10:1 panorama, 40 px) stay finite on both models. A pass that is not finite
  is computed again in fp32 (`vision-fp32-fallback` in the perf log; none seen).
- THE SINGLE-IMAGE FIXTURE IS A NOISY GAUGE AT THIS LEVEL. fp16 in one part of the tower at a time
  (patch embed, attention, MLP, merger, SDPA i/o) moved Small's `image_ref` cosine non-additively:
  attention alone 0.99831, MLP alone 0.99788, both together 0.99887. The same run with the backbone
  in fp32 (as the reference runs it) puts the fp16 tower's own cost at 0.9985 against 0.9994 for
  fp32. VisionEncoderTests now holds fp32 to the reference at 0.999, the shipped fp16 path to the
  reference at 0.998 and to fp32 at 0.999 (measured 0.99903 / 0.99921).
- MLX 0.31.1 REUSES A COMPILED KERNEL ACROSS fp16 AND bf16. A compiled graph's kernel name records
  each type as kind plus size (`compile.cpp`: `kindof(dtype) << itemsize`), so both are "f2": with
  fp16 arms run after bf16 ones in one process, the fp16 tower came out NaN; in the other order the
  bf16 arms came out at cosine 0.35. Any two compiled graphs of the same shape collide, in different
  closures too (mlx#3427, fixed in core 0.31.2). Nothing shipped mixes them - the backbone's compiled
  graphs are bf16, the towers' fp16 or fp32 - and that is now a rule (CLAUDE.md).
- THE IMAGE BACKBONE PASSES OF A CHUNK ARE BATCHED (`OmniImageEncoder.backboneGroups`: sorted by
  length, a group grows while padding stays under 20%). One image per forward was ~54k tok/s; a
  group runs ~69k: the backbone 343 -> 266 ms per 46 images. Batched vectors are exact under any
  regrouping and 0.99994 against the B=1 compiled path, the rounding the text path has always had
  (`batchidentity`: 0.99993), so `imgbatchparity`'s gate is 0.9999 now. Tags of 39 of 46 images
  identical; the rest swap words among the last two, where scores are near-ties.
- RoPE, THE CASTS AND THE RELAYOUT FOR VISION ATTENTION ARE ONE METAL KERNEL (`ropeQKV`). One block
  at n=8192, 12 heads of 64 (`towerops`): QKV GEMM 1.51 ms, RoPE 1.05 eager / 0.85 compiled+casts,
  SDPA 1.35-1.55, output copy 0.27, projection 0.68, residual add 0.26 - the RoPE and the casts were
  ~40% of the GEMM+SDPA work, all data movement. The kernel reads the QKV output once and writes the
  SDPA layout: 0.565 ms, image path +3% once warm; differs from the separate path in ~1 of 50,000
  values by one 16-bit step (vectors 0.99992-1.0). MLX builds it from source on first use (~0.1 s),
  inside the load-time media probe. OMNI_FUSED_NORM=0 takes the separate path.

Together, same machine, baseline binary interleaved (three rounds; peak = process footprint from
`/usr/bin/time -l`, which includes MLX's buffer cache - the app bounds that; MLX's own active peak
during image embedding is ~1.0 GB lower on Nano and ~1.7-1.9 GB on Small):

      Nano images     30.0-30.5/s -> 35.5-35.9/s (+17%)    peak 17.1 -> 12.5 GB
      Nano tagging    150.5 -> 121 ms per 8 photos (-20%)   peak 6.4 -> 4.9 GB
      Small images    9.9-10.1/s -> 11.4-11.6/s (+15%)     peak 18.7 -> 14.6 GB
      text            85,026-85,191 -> 84,992-85,225 tok/s, vectors bit-identical
      queries         2.36 -> 2.39 ms; video indexing within noise
      eval            Small MRR 0.925 -> 0.925 (every tag identical); Nano 0.900 -> 0.896 (one query,
                      "Geige", swapping two photos of one series at rank 1-2)

MEASURED AND NOT DONE:

- FUSED q/k/v AND gate/up IN THE TEXT BACKBONE (`projab`, bf16, Nano shapes): at the indexing shape
  (M 2400) three GEMMs 0.584 ms against one wide GEMM plus slices 0.613; gate/up 1.247 against
  1.227. Only small M gains (M 400: 0.314 -> 0.266), and queries are already 2.4 ms. Not worth a
  format change.
- THE AUDIO TOWER (`audiomem`, `audiobench`, 11 clips, 172 s). Windows grouped by length into one
  SDPA call per layer: 1 ms a clip, +514 MB MLX peak (contiguous q/k/v for every window at once).
  Fused q/k/v: 1-3 ms a clip, +46-91 MB. fp16 (throughout, or under an fp32 residual): the fixture
  0.99987 -> 0.99825 / 0.99870 - the tower is 32 layers deep - for 0-3%. The fp32 arithmetic it gets
  by promotion stays, and so does the code. Upstream's 1.7-3.2x on batched windows is real for
  attention, which is not where a 32-layer, 1280-wide tower spends its time.
- THE ANE: already measured for this model (ocr.md: its MLP runs at 0.48x the GPU there; the ported
  tower at 0.16x).

ON M5, NOT MEASURABLE HERE: MLX routes GEMM and SDPA to the GPU's matrix units ("NAX") on macOS
26.2+ for fp16/bf16, and for fp32 as TF32 unless MLX_ENABLE_TF32=0 - which is the default - so the
fp32 towers have been running at TF32 precision on M5 all along, unseen by gates measured on M3
(mlx#3534, #3897: TF32 matmul error ~5e-2 on M5 against ~4e-5 on M4). The fp16 tower is native
there. Moving the pin: mlx-swift 0.32.3 is the first safe release (0.32.2 crashes below macOS 26.4)
and brings the compile-deadlock and collision fixes; not done here - its decode regression (ocr.md,
"MLX 0.32") is still unexplained upstream.

ALSO: `TextStreamTests`' long-data-file test failed ~half its runs, at HEAD too: its stale row took
the file's mtime from FileManager's Date, a few ulps from the crawler's reading. It reads the
index's own value now; 8 of 8.

## The query that waited out the hold (2026-10-22)

AN AGENT'S QUERY WAITED FOR THE WHOLE INDEXING HOLD IN FLIGHT. The gate (`OmniEngine.run`) yields
only between holds, and a hold is a whole text flush (uncapped on a wide GPU) or a 16-image call. The
window's search stamps `interactiveQueryActive` 180 ms ahead through the keystroke debounce, so the
indexer is already carving when it arrives; a served or linked query has no keystroke and waited out
whatever was running. `omni-verify querylat <nano> <imageDir> [samples]` times the first query of a
burst, the way each surface issues it (Nano, M3 Ultra, 60 samples a load; p50 / p90 / max ms):

| | idle | text indexing | image indexing |
|---|---|---|---|
| typed (fused graph, 180 ms lead) | 5.3 / 6.5 / 7.2 | 16.6 / 33 / 37 | 22 / 164 / 170 |
| served (`embedQuery`, no lead) | 5.6 / 7.1 / 9.2 | 83 / 170 / 176 | 175 / 339 / 358 |
| ungated GPU op (what the scan pays) | 1.8 / 2.1 / 4.2 | 13.6 / 27 / 32 | 5.1 / 44 / 59 |

The last row is the floor: the GPU itself frees up within one command buffer. The wait is the gate.

FIXED BY A HAND-OVER INSIDE THE HOLD (`yieldToWaitingQuery`, passed to the encoders as `yieldPoint`):
when a query is queued, the holder drains what it has in flight, hands it the gate and takes it back,
so the query runs exactly as it would between two holds. Points: before each text batch after the
first (the pipelined batch in flight is read back first), between image tower chunks, and between a
chunk's tower and its backbone (`eval(perImage)` already syncs there). Served, after:

| | text indexing | image indexing |
|---|---|---|
| served, before | 83 / 170 / 176 | 175 / 339 / 358 |
| served, after | 36 / 52 / 56 | 31 / 98 / 107 |

- Vectors are bit-identical with a query handed over mid-flush and mid-call (`QueryHandOverTests`;
  each test first proves a hand-over happened, and both FAIL with the hand-over switched off).
- No throughput cost with nobody searching, interleaved against HEAD: text 82,840-82,918 vs
  82,903-82,916 tok/s, images 33.0-35.7 vs 35.7-35.8/s. Nobody waiting costs one lock read a batch.
- The handed-over stretch is subtracted from `gpuBusySeconds`, which books the whole hold.
- THE REMAINING BOUND IS ONE TOWER CHUNK: 70-127 ms here (8,192 patches = 2,048 merged tokens per
  forward; `OMNI_MEDIA_TIMING=1`), proportionally more on a small GPU. A smaller patch budget would
  shorten it; its throughput cost is not measured. Audio is not split: an audio batch is one forward
  with no sync inside (the interactive per-clip carve still covers typed queries).

THE CHUNK IN FLIGHT, CARVED (2026-10-26). The interactive carve (one image per gate hold while someone
searches) was decided once per call, so a batch that began before the first keystroke ran to its end
in full chunks and a typed query waited behind the chunk in flight. `carve` is now asked before each
chunk inside the call (OmniImageEncoder.encode): while the 2 s activity window is open a chunk is one
image. `querylat`, 16 mixed images (9 screenshots of 4,000 patches, 7 photos of 1,024), interleaved,
typed p50 / p90 ms:

| | carve per chunk | per call only |
|---|---|---|
| chunks of 8,192 patches (shipped) | 21 / 62, 33 / 183, 23 / 52 | 35 / 114, 24 / 65, 48 / 115 |
| chunks of 32,768 (a slower GPU's chunk time) | 46 / 129, 52 / 199 | 85 / 210, 53 / 289 |

  On this GPU a full chunk mostly ends inside the keystroke's 180 ms lead, so the gain is modest and
  noisy here (the live app was indexing on the same GPU); where a chunk outlasts the lead it is
  clear (max 155 / 211 against 259 / 535 ms). Image indexing with nobody searching is the same path:
  160 images, six interleaved pairs, -0.2 / 0.0 / -0.5 / +1.4 / +0.5 images/s and one pair the live
  app disturbed. A SMALLER PATCH BUDGET instead (4,096 always): typed p50 23 / 27 against 65 / 51, but
  image indexing 6% slower (19.9 / 18.5 / 19.7 against 19.0 / 17.0 / 18.6 images/s) - not taken.
- RETRIEVAL, the extreme case: the eval bed indexed from scratch twice, normally and with EVERY image
  batch carved (a measurement switch, removed), 440 queries: the per-tag table identical in every
  row (ALL MRR 0.890, R@1 0.83; gen-image 0.773, image 0.774, image-ml 0.623 in both), absent-query
  AUC 0.983 / 0.982, three queries moved by one or two places among near-ties (32 -> 34, 5 -> 6,
  6 -> 5).
- NOT BIT-IDENTICAL, AND NEVER WAS: an image alone in a chunk and the same image packed with others
  agree to cosine 0.99991-0.99992, not to the bit (the fp16 kernels tile by the packed row count).
  The per-call carve has always produced that; its comment said bit-identical.
  VisionEncoderTests.testCarvedChunksMatchPackedChunks holds it at 0.9995 (fp16 against fp32 is
  0.999).
- A PROBE BUG: `querylat` reused its query texts across its idle, text and image passes, so since the
  engine began keeping query vectors every served query after the first pass was a cache hit and
  read 0.0 ms. The texts carry the pass now.

THE ENGINE KEEPS QUERY VECTORS NOW (`cachedQueryVector`, 256, LRU), moved from AppModel, which kept
the window's own and nobody else's. Every caller shares it: the window's re-runs, served search (an
agent paging with `offset` re-runs the whole search), linked Macs, and `search_inline`, which embedded
its query twice (`searchInline`, then `passages(vector: nil)`) and now hits on the second. A hit takes
neither the gate nor the GPU. Cleared by every text-encoder swap (weight recovery), which the window's
cache was not; a vector computed before a swap is refused (`encoderGeneration`).

THE NEURAL ENGINE QUERY ENCODER: BUILT, PROVEN, NOT SHIPPED (Han's call). The idea is laya-apple's
(github.com/tc3oliver/laya-apple, 2026-09): short requests on the ANE stay out of the GPU's queue,
which is concurrency, not speed. `Tools/ane/build_nano_query.py` builds Nano's backbone as a Core ML
program in the ml-ane-transformers shape (1x1 convs on (1, C, 1, L), heads split on channels, the
attention as the two einsum forms coremltools accepts, RoPE folded into the q/k projections as
`conv(x, W) * cos + conv(x, P W) * sin`); `omni-verify anequery <nano> <dir> <imageDir>` measures it.
- PLACEMENT: all 1,016 ops of the L32 program on the ANE (`MLComputePlan`). The 2026-09 Small port fell
  off it at the attention's reshape to (H, D, L); this one does not.
- LATENCY, idle: ANE 2.66 ms, GPU `embedQuery` 2.37, CPU-only 5.04, CPU+GPU 8.88. Under indexing,
  interleaved with the served GPU path (both after the hand-over): text 3.6 / 4.1 / 4.2 against
  38 / 53 / 57, images 3.8 / 4.2 / 4.2 against 31 / 84 / 95. Independent of the load - ONLY once the
  embedding rows are read from the table's memory on the CPU: an MLX gather queues on the GPU, and
  with one the ANE path measured exactly the GPU path's wait (36.8 against 34.1 ms).
- PARITY, 480 eval queries: cosine to an fp32 encoder median 0.99903, min 0.99608; the shipped bf16
  GPU path 0.99996 / 0.99989. The same program in fp32 on the CPU scores 0.99992, so the graph is right
  and the loss is fp16 arithmetic on the ANE. RMSNorm as LayerNorm of [x, -x] (ANEMLL's form) measured
  the same, 0.99903.
- RETRIEVAL IS UNCHANGED, with the ANE vectors swapped into the eval (a control run with the GPU's own
  vectors through the same hook reproduced the baseline exactly): MRR 0.896 -> 0.901 over 125, 0.889
  -> 0.891 over 440; 8 rank changes, 4 up and 4 down, all near-ties.
- MEMORY: one L64 program serves every query at the same latency (2.76 against 2.68 ms bucketed), so
  one copy of the fp16 weights, 254 MB. Core ML holds it outside the process: phys_footprint moved
  +1 MB, and system wired memory swings +-500 MB between readings here. `sudo footprint aned` is the
  measurement still owed.
- WHY IT IS STILL OPEN: the ANE is the same 16-core unit on every M-series chip while the GPU scales
  with its cores, so the hand-over's one-batch or one-chunk bound grows on a base Mac and the ANE's
  ~3-4 ms does not (not measured here). Against it: a second implementation of the backbone to keep in
  step with every checkpoint (built with coremltools, re-proven each time), ~250 MB to ship and hold,
  Nano only (Small adds GQA and q/k norms at ~1 GB), and the search's scan still runs on the GPU
  (the ungated row above).

THE NEW FRAMEWORKS (surveyed 2026-10-22): Rapid-MLX, Sushi, VeloxQuant-MLX, Liquid's DSpark and the
mlx.fast arena are decode-side (speculation, continuous batching, KV compression, MoE GEMM tuning on
M5), with nothing for a prefill-only encoder; laya-apple is the lead taken above. MLX core 0.32.4
(2026-10-14) is not in an mlx-swift release yet.

## Repeated work, done (2026-10-22, Han's plan)

Seven places the model ran twice for the same input, found by reading the code (how often each
happens in the field is not measured). Each fix has a test that fails without it.

- THE RE-TAG DROPPED TEXT, A SHIPPED BUG. The backfill and Generate Tags re-embed a picture for its
  tags with dedup off (forceFreshEmbed + hqMediaTags), and with dedup off no content key was
  computed - and the screen-text lane reads a file's text under that key. So a re-tagged
  screenshot or scanned PDF LOST ITS TEXT ("[]" after, three lines before), and the enrichment
  ledger already counted the file done: every screenshot the lazy backfill touched (any that
  showed up in a search) stopped being findable by its text. It also re-embedded a video's
  soundtrack, a forward a minute. Now a re-tag of a file unchanged since indexing (the stored
  modification time and size, which the crawl trusts) keeps its text and soundtrack rows
  (`retagStoredExtras`); a long medium's turns write over their own rows only and keep them in
  place. A scan decodes as kind text but stores its pages as scan: the extras are the text and
  audio rows, not "other kinds than the item's". EnrichmentTests and ScanTextTests (short and
  45-page) fail on HEAD. A batch that gives way to a search re-queues only its unfinished files.
- MEDIA IS KEYED BY WHAT THE MODEL SEES. A still's rows carry the hash of its preprocessed patches
  and an audio window's the hash of its mel (`imagePayloadKey`, `audioPayloadKey`), so a change of
  bytes that leaves them alone - an EXIF or XMP edit, rewritten ID3/LIST tags, a re-muxed
  soundtrack - reuses: a still gets its stored rows back at decode (tags and screen text with
  them), an audio window its vector in the stream. The hash runs on the parallel decode stage:
  10.3 ms for the largest still the tower takes (31.5 MB of patches), 2.1 ms for a typical one.
  Image indexing interleaved against HEAD: camera-size JPEGs 8.7-9.0 vs 8.8-8.9/s, small images
  21.0-21.3 vs 20.5-21.2/s. Rows stored before this keep their vector-hash keys until re-embedded
  once. NOT DONE: video frames (a re-muxed video embeds its frames again; its soundtrack is reused).
- CONTENT THAT COMES BACK IS NOT EMBEDDED AGAIN. A content whose last file goes took its vector
  with it, so a file restored from the Trash, a branch switched back or an edit undone went through
  the model again. The store now keeps the vectors of what it releases (`released`, 16 MB in
  memory, about 10,000 vectors at 768 dimensions), with a picture's tags and its file's name (an
  untagged picture's snippet is its name and must not return under another). Text chunks, audio
  windows and stills read it before embedding. Not in the database: coverage, the free list and
  the refcounts all hold that a content no file points at is gone. Cleared on a wipe, gone at
  relaunch. Taking a folder, a kind or an extension out keeps nothing, and a large delete keeps at
  most 16 MB: copying every released vector made the 2.35M-file folder delete 478 s -> 548 s.
  `mutbench --crud` on fresh clones of the 9.7M-row bench index, back to back against HEAD: 2,000
  files in batches of 200 6.48 vs 6.42 s, 20,000 in 2,000s 26.07 vs 25.03 s, the 2.35M-file folder
  530.6 vs 526.4 s; search latency the same, every audit clean. (The folder delete holds ONE
  search ~125 s on HEAD too, max 120-130 s in every run: pre-existing, not looked into here.)
- PDF PAGE PICK keeps its page vectors in the engine's window cache (WindowVectors): a second pick
  of the same PDF embeds nothing. NOT DONE: a short PDF cut by page still embeds its neighbours on
  the first pick.
- LINKED MACS: a text query carries the vector this Mac already holds (the engine's query cache)
  to a Mac in the same space that says it uses both (`Space.fusesText`, absent from older Macs,
  which keep getting text only).
- PASSAGE WIDTH: MCP's default 200 -> 220, the window's (`Indexer.defaultSnippetLength`), so the two
  surfaces cut the same windows and share their vectors. `search_inline` keeps 400, its own reading
  width.
- THE MODEL-STAMP PROBE is embedded once per encoder (`vectorSpaceProbe`): bootstrap, every pass
  and each Link connect asked for it, and Link kept a copy an encoder swap never cleared.

## The Neural Engine, measured again from scratch (2026-10-22)

Han's rule: September's numbers (ocr.md: the Small tower via CoreML at 0.16x, and "not on the ANE
at all") do not count; measure again. Nano's backbone in the ANE shape (Tools/ane/build_nano_query.py,
now with `--batch`) is all on the ANE at indexing shapes too. M3 Ultra (80 GPU cores, two 16-core
Neural Engines), random token ids, no padding:

| shape | ANE tok/s | GPU tok/s |
|---|---|---|
| L512 x1 | 35,267 | - |
| L512 x8 | 27,315 | 98,568 |
| L128 x8 | 41,051 | 104,594 |
| L512 x8, two ANE streams | 27,367 | - |

`omni-verify anebench <nano> <nano_L<L>_B<B>.mlpackage> gpu|ane <seconds> [streams]`. One program
uses one Neural Engine (a second stream adds nothing). On this GPU the ANE indexes at 0.36x.

ENERGY (Tools/ane/powerlog.swift: IOReport's Energy Model, sudoless; system-wide, read against an
idle window of the same length): the GPU draws 145 W indexing, ~1,556 J per million tokens on the
unit; the ANE 4.8 W, ~231 J per million (its window also holds ~7 s of model load). About 6.7x less
energy per token, at a thirtieth of the power.

CONTENTION, Han's question (another app on the GPU, e.g. a renderer): Tools/ane/gpuhog.swift, a
separate process of back-to-back fp16 4096^3 MPS matmuls, 24.9 TFLOPS alone.

| | the other app | Omni indexing |
|---|---|---|
| Omni on the GPU beside it | 24.9 -> 17.2 TFLOPS (-31%) | 98.5k -> 34.5k tok/s (-65%) |
| Omni on the ANE beside it | 24.9 -> 24.7-24.8 (-0.7%) | 35.3k -> 35.2k (0%) |

So with the GPU busy the ANE indexes faster than the GPU does, even here, and leaves the other app
its GPU. On a base Mac (10 GPU cores, one 16-core ANE) the GPU would be about an eighth of this one
if it scaled with cores and the ANE about this one's: not measured, no small Mac here.

QUALITY ON PASSAGES is the open question: 200 chunks of the bed's documents, median 512 tokens,
cosine to an fp32 encoder: ANE median 0.99830, min 0.99682; the shipped bf16 GPU path 0.99996 /
0.99992 (`omni-verify anepassage`). Queries at 0.999 left retrieval unchanged; passages at 0.998
must be judged with an index built on the ANE.

## The Neural Engine in the app (2026-10-22)

Han: Nano and Small on the Neural Engine, a choice in Settings > Performance (first) and on the screen
after the model download, the Neural Engine the default for new installs.

HOW IT RUNS. `ANETextBackend` runs the text backbone as one Core ML program per model, one fixed-shape
function per length (32 ... 2048) sharing one copy of the weights. An enumerated-shape single function
was measured and rejected: 51.5 s to load and every length at about half its fixed-shape speed (E5RT
refuses inputs with known strides for flexible shapes). Inputs are the token rows read from the
embedding table's memory, the rotary tables (positions 0 ..< L, inputs so media can use them too), a
mask and a one-hot pick; output the final-normed pooled hidden.

NO WEIGHTS SHIP. The app carries each program's graph (Resources/ANE/*.mlmodel: Nano 2.3 MB, Small
11 MB) and a recipe; `ANEProgram` writes the weight file from the app's own WeightStore (each blob a
tensor as is, scaled, rotated, tiled, or a graph constant: Tools/ane/extract_recipe.py), compiles it
into Application Support/Omni/ane, and uses it ONLY if the file's SHA-256 is the recipe's - the bytes
built and measured, or the GPU. bf16 widens to fp16 exactly, so building from the app's in-memory
bf16 weights makes the two identical (ANEProgramTests). fp16 goes through vImage (`Half`): `Float16`
does not exist in the universal app's x86_64 slice. The first load compiles for the Neural Engine
(Nano 41 s, Small 195 s, in the background; text stays on the GPU meanwhile); after that 1.3 s.

NANO: latency L32 2.7 ms, L128 3.0, L512 15.6 (32.7k tok/s), L1024 55.8, L2048 177. Cosine to fp32:
queries 0.99901 median, passages 0.99835. An index built ENTIRELY on the Neural Engine, fresh, against
one built on the GPU, same code: MRR 0.889 -> 0.890 over 440 queries, 9 of 479 ranks moved (5 up, 4
down), every document tag identical. Not the norms: x / max|x| first (Small's fix below) measured the
same parity and 30% slower at 32 tokens. Nano has no q/k norm, so its attention logits are large and
fp16 arithmetic on them is where the 0.998 comes from; retrieval does not see it.

SMALL: the first port read 0.99471 / 0.97473 on passages. Measured in MLX, not guessed: from layer 3
the attention sink (token 0) carries |h| ~ 23,900, so the l2 of x/64 (Nano's RMSNorm) summed to
~139,000 and overflowed fp16 in every later layer. Scaled out first (y = x / max|x|, then
y / sqrt(mean(y^2)), exact for RMSNorm; per head for the q/k norms, by split maxima and indicator
convolutions): queries 0.99990 / 0.99910, passages 0.99986 / 0.99939, against the GPU's 0.99994 /
0.99996. MLX fp16 on the GPU (fp32 sums) reads 1.00000: fp16 storage is fine, the sums were not. Speed
L32 10.3 ms, L128 9.7k tok/s, L512 6.5k (GPU 23.1k here). ANE-built index: MRR 0.932 -> 0.933, 5 of
479 ranks moved, each by one place.

IN THE ENGINE: `setComputeUnit(.neuralEngine)` routes queries, passages and indexing flushes to the
backend, which takes no GPU gate. On the GPU still: the media towers and their injection, a sequence
past 2,048 tokens, and the model-stamp probe (always written by the GPU path, so a stored stamp never
reads as weights that moved). Headless tools: OMNI_COMPUTE=neuralEngine [OMNI_ANE_CACHE=dir].

THE CHOICE: new installs (no index on disk) see one screen after the download; installs with an
index are not asked. The facts shown are the ones true on every Mac (power, the GPU left to other
apps); speed is not, it depends on the Mac. Han, 2026-10-23: EVERY INSTALL STARTS ON THE GPU - the
screen preselects the GPU and shows it on the left, the Neural Engine on the right, so nothing
changes for a user who just clicks Continue.

NOT DONE YET, and why it matters: the program is held by the system outside Omni's memory (Nano
~255 MB, Small ~1.06 GB fp16) ON TOP of the GPU backbone, which stays for the long-sequence fallback
and the stamp probe. The towers and the tags moved to the Neural Engine on 2026-10-23 (next section).

## The Neural Engine, all or nothing (2026-10-23)

Han: the image and audio towers ported and tested before more UI; then "it will be all or nothing":
Neural Engine mode never races the GPU, GPU mode races it at full speed; then "that one time build is
way too slow... check what others do".

THE TOWERS ARE BLOCK PROGRAMS, NOT BAKED GRAPHS. The first port baked every layer's weights into one
graph per input size, like the text program. Measured on a quiet machine (Nano, fresh cache): first
launch 15.6 min - text 43 s, vision 651 s (8 sizes; the 5,120-patch one 192 s), audio 241 s.
ANECompilerService compiles on ONE core, for every process on the Mac, in one queue, and keeps
compiling after its client dies (it runs as root; an abandoned compile held the queue ~40 min until
`sudo killall ANECompilerService`). Compile time is linear in graph size: 12 x 15.8 s for one
photo-size vision layer = the 192 s baked tower. Draw Things (2026-04) and oMLX (MLP only on the
Neural Engine, attention on the GPU; first request 5.7 -> 69.6 s with its compile) both keep the
Neural Engine's programs small. Measured, photo-size vision layer unless noted:

    form                                   compile   per layer   note
    baked weights (the old towers)         16 s/layer  33 ms     queries blocked at 128
    WEIGHTS AS INPUTS, matmul    (kept)    15.8 s      38.7 ms   all 2,000 ops on the ANE
    weights as inputs, 1x1 conv            15.8 s      45.1 ms   and refused at batch > 1 (audio)
    all heads in one einsum                 4.4 s     100 ms     220 ops, 2.6x slower
    scaled_dot_product_attention op          -           -       ANECCompile() FAILED on M3
    weights as Core ML state                 -           -       ANE inference error 0x1d
    12 layers' weights as inputs, text       -           -       Core ML cannot run it

  The cost of weights as inputs is a copy per call (~13 GB/s; IOSurface-backed arrays 1.6 -> 1.4 ms
  at 256 patches, so not the fix): nothing at photo size, 1.3-1.9 ms a layer at 32 tokens, which is
  why TEXT STAYS BAKED (a Nano query 2.7 ms baked, ~16 ms as blocks; Small's 28 layers worse).

  Queries per attention block: at most 128 for the towers (5,120 patches 750 -> 400 ms against 256;
  512 no better), 256 for text (L2048 167 -> 102 ms, compile ~20 -> 52 s). Two simultaneous
  requests on the Ultra's two Neural Engines: +15% (vision), +3% (text) - one at a time.

EVERYTHING COMPILES ON FIRST USE (ANEBlocks.Functions): Neural Engine mode is ready when the text
weights are written and the shortest length compiled - Nano 7.2 s, Small 27 s - and every other size
compiles the first time an input needs it: Nano vision 5,120 patches 16.9 + 1.5 + 1.7 s, 1,024
3.8 s, audio ~1 s a size; text L256 6.6, L512 12.3, L1024 19.9, L2048 52.8 s (Small 23-35 s a
length). The towers ship COMPILED (Resources/ANE/*.mlmodelc, Nano 4.4 MB + 316 KB, no weights
inside) and take the app's own weights as fp16 arrays: no weight file on the Mac, no recipe.

SIZES: images 1,024 ... 5,120 patches (the preprocess's pixel range; a phone photo is always 5,120:
13 of 19 photos on this Mac are past the cap); video slices to 8,192 (6 frames of 1568 px: 16:9 5,488,
4:3 7,252, square 8,100); audio windows to 60 s (30 chunks of 2 s). A video segment's backbone
sequence past 2,048 tokens (HD video, to ~6,300) runs one layer a call: "The long sequences" below.

RESULTS, Nano, through the engine (omni-verify aneengine), against the GPU:

    input                  vector cosine min / median   tags agree   GPU    Neural Engine
    images 512 px x46      0.99681 / 0.99902            0.80          24 ms    84 ms
    photos 1568 px x46     0.99356 / 0.99782            0.73         112 ms   625 ms (1,047 baked)
    video x3 (small)       0.99862 / 0.99875            0.87          22 ms    87 ms
    audio x11              0.98773 / 0.99855            -             85 ms   321 ms (172 baked)

  Small: photos 0.99450 / 0.99801, 337 vs 2,035 ms; audio min 0.97449. Tag QUALITY (tageval, COCO-150,
  mAP base / with crops): native size GPU 0.647 / 0.697, ANE 0.649 / 0.691; photo size GPU 0.672 /
  0.694, ANE 0.663 / 0.692 - within noise. Search (440 queries, an index built entirely on the
  Neural Engine against one built on the GPU): MRR 0.892 vs 0.889, images 0.812 vs 0.774, audio 0.849
  vs 0.794, no fallback.
  - Photo tokens are ~0.978 to fp32 on the Neural Engine in every form tried (baked, blocks, conv,
    either LayerNorm): fp16 attention over ~5,000 keys. Small images 0.9975. It washes out by the
    vector and the tags.
  - Audio's weak tokens are loud passages (|h| ~500 in the last layers) where fp16 activations drift
    from the GPU's fp32 (its bf16 weights promote against the fp32 mel, so the GPU path IS fp32): clip
    3, token 115 at 0.659. Core ML's CPU run of the same program drifts the same way; the baked
    program drifted more (0.622 vs 0.981 at that token). `omni-verify aneaudiotokens` shows it.
  - Neural Engine outputs come back with the last axis padded (100 -> stride 128); fed back as the
    next call's input they read correctly (a dense copy changed nothing).

MEMORY: the towers' fp16 arrays first sat beside the GPU copies of the same towers - an isolated
instance at 4,073 MB on the Neural Engine against 2,635 MB on the GPU. In Neural Engine mode the GPU
towers are released once each program's smallest size loads (setComputeUnit; a Mac whose Neural
Engine refuses one keeps that tower on the GPU): 3,657 MB, and 2,190 MB once the text encoder was
built again from the store without them - Qwen3Backbone keeps the WeightStore it was made from,
every tensor in it, as setTowers already knew. The vision program's helper tower gets only the
position table for the same reason. A sequence past every text program (none that the app makes)
or text back on the GPU runs the programs' tokens through the GPU backbone (OmniTextEncoder.encodeMedia, the
wrapper built once in Qwen3Backbone.mediaSequence); a switch back to the GPU loads the engine again
(AppModel.reloadEngine) and the programs serve media until it is in. ANEModeTests holds all of it;
its first run caught images returning nil in that switch.

THE SWITCH (Han, 2026-10-23: a toggle, a one-time build with progress, then everything on the
Neural Engine). Settings > Performance > "Use the Neural Engine (ANE)", one line of caption under it
(energy, the GPU left to other apps); the comparison grid that sat under it was removed, and every
mention in the UI reads "Neural Engine (ANE)". Turning it on compiles EVERY function of the model's
programs once, with a progress bar under the switch and under the bar what it compiles and the time
left ("Compiling the image model · About 3 min left": the rate so far over the remaining cost, shown
from 5% on - one compile in, it read 10 minutes for a build of 6.5), while the GPU keeps serving;
then text and towers switch over together and the GPU towers are released. A stamp
(cache/<model>.prepared: macOS version + the programs' bytes) skips the build next time - a
relaunch or a later switch-on is ready in ~2 s, each function loading from the system's compiled
form in ~0.4 s when first used. Turning it off mid-build cancels between compiles (one in flight
finishes - it cannot be interrupted); builds are single-flight, so a quick off-on never runs two
writing one weight file. Off after a finished build reloads the engine (towers back on the GPU).
The switch is locked while the benchmark runs, and the benchmark will not start during the build:
either would measure the other.
  - One-time build, Nano, measured in the app: text 113 s (L2048 56 s), vision ~3 min (11 sizes,
    the photo size 18 s), audio ~10 s - about 5 minutes.
  - Stress (isolated instance, the 226-file eval bed indexed from empty, a served search every
    0.5 s, the switch flipped on / off / on / off 5 s into a build / on-off-on / off / on over 15
    minutes): 1,373 searches all answered (p50 19 ms, p99 54, max 75), none empty, 226 of 226 files
    indexed, no error, peak footprint 4.47 GB during the reload that brings the GPU towers back
    (old and new engine both resident for a moment).

THE BENCHMARK (Settings > Benchmark this Mac, `omni-verify bench`, full scale, M3 Ultra, each arm
back to back with nothing else running; the report records `computeUnit`, part of its identity):

    row                                     Nano GPU    Nano ANE    Small GPU   Small ANE
    text indexing, tokens/s                 77,770      22,630      19,580      5,090
    index one image, p50 ms                 13.4        42.0        46.0        130.2
    whole pass, same files, s               7.2         26.9        29.1        126.0
    image / audio / video query, p50 ms     27/72/80    85/317/192  66/83/131   256/372/431
    text query, filtered query              equal (the engine's query cache answers both)
    search while indexing, p50 / p95 ms     66 / 96     5.1 / 18    -           -
    indexing lost, a GPU app running        18.1%       0%          19.4%       0.1%
    peak memory, indexing every kind, MB    11,330      8,894*      9,949       7,440
    at rest, model and index loaded, MB     9,083       8,382*      7,656       6,904
    peak deleting and compacting, MB        10,200      8,998*      8,708       7,520

  * with the fix below; before it 9,952 at rest and 10,450 / 10,540 at the peaks: every function
    the one-time build had loaded stayed loaded, each holding the runtime's working buffers. The
    build now lets each go once compiled, and a size unused for 2 minutes is released (the three
    query lengths stay): the first use after costs a reload (image query max 809 ms, p95 93).
    Small's one-time build: 760 s.

ALSO: Half rounds fp16 subnormals as numpy does (vImage was one step off on 29 of 488 audio blobs).
Builders run from Tools/ane with coremltools' model load skipped: loading a converted model made
ct.convert compile it for the Neural Engine, minutes per size, thrown away.

## The long sequences: HD video on the Neural Engine (2026-10-23)

A video is embedded a 240 s segment at a time, six frames of up to 1568 px, three temporal slices:
the backbone sequence is ~4,130 tokens for 1080p 16:9, ~5,450 for 4:3, ~6,090 square (the pixel
budget caps any segment at 6,272 media tokens), ~2,100-2,800 for 720p. Past the baked program's
2,048 those ran the GPU backbone - the one thing Neural Engine mode still sent there.

BAKED LONG LENGTHS ARE OUT (measured, one at a time, each compile alone on the queue):

    baked length         compile     per call
    Nano 3,072           222 s       188 ms
    Nano 4,608           363 s       600 ms
    Nano 6,144           742 s       1,200 ms
    Small 4,608          4,453 s     3,000 ms

ONE LAYER AS A BLOCK (Tools/ane/build_text_blocks.py; anepar, zero inputs), per layer:

    form                                 Nano 6,144         Small 6,144
    queries in blocks of 256             7.8 s / 127 ms     13.0 s / 222 ms
    blocks of 128               (kept)   17.3 s / 52 ms     -
    128, causal keys sliced     (kept)   -                  30.0 s / 77 ms
    256, causal keys sliced              -                  13.7 s / 107 ms
    64 (sliced for Small)                53.2 s / 51 ms     89.8 s / 67 ms

  At 3,072: Nano 4.1 s / 18.2 ms, Small 5.0 s / 36 ms (blocks of 256). The causal slice: a query
  block reads only the keys up to its own end, the keys before it unmasked and its own block under a
  128 x 128 triangle - half the attention, and no (L, L) mask input (82 MB at 6,400).

THE WEIGHTS ARE THE BAKED PROGRAM'S OWN. Each layer's tensors are already in the compiled text
program's weight file, fp16, scaled and rotated as the layer wants them; ANETextBackend maps that
file (copy-on-write, nothing writes it), finds each blob from the file's own records in the
recipe's order (ANEProgram.blobOffsets: any disagreement and there is no long path), and hands
each layer MLMultiArrays over the mapping. No second copy, nothing converted per call; the copy
Core ML makes per call is ~19 MB a Nano layer, ~38 MB a Small one. The final RMSNorm runs on the CPU
in fp32 at the rows wanted (the last token for the vector, every row for the tags).

Buckets 2,560, 3,072, 4,224, 4,992, 5,504, 6,400 (the shapes above plus margin). The one-time build
compiles them with everything else: Nano +83 s (8.7 ... 18.9 s a size), Small +132 s (11.9 ... 33.4 s).

RESULTS (omni-verify aneengine, 8 videos: generated 960x720, 1280x720, 1920x1080, 1620x1080,
1440x1080, 1080x1080, 1080x1920, and a 1080p phone clip), against the GPU:

    model   vector cosine min / median   a segment, GPU    Neural Engine   handed to the GPU
    Nano    0.99656 / 0.99758            175 ms            1,767 ms        0
    Small   0.99572 / 0.99735            430 ms            3,541 ms        0

  OmniEngine.neuralEngineFallbacks counts every input the mode hands to the GPU (each also logged
  `ane-fallback`); ANEModeTests asserts zero for a 1080p segment, at cosine > 0.99 to the GPU.

IN THE APP the frames come from the settings (up to 32 distinct frames a segment at 1024 px), so any
segment with motion is past 2,048 tokens and most reach the 6,400 bucket (16 slices, the pixel budget
binding). Generated 64 s clips whose every frame differs, keyframe each (AVAssetImageGenerator takes
the nearest keyframe: a clip with one returns one frame): 3 of them in 8.7 s on the Neural Engine
against 1.7 s on the GPU, `B6400` used, nothing handed to the GPU, the footprint while they ran 3.2 GB
against the GPU's peak of 4.2 (the tag scores over ~5,800 rows cost the same ~1.2 GB either way).

THE TOWERS WERE HELD TWICE AROUND THE SWITCH. Footprint each second of a launch in Neural Engine
mode: 5.3 GB at second 5, 2.9 a second later when the GPU towers went. Two causes: the towers' arrays
were built before the one-time build (so its minutes held both copies; 3.87 GB in the Settings
screenshot mid-build) and each tensor went through an MLX fp32 copy that MLX's allocator kept. Now
the build compiles the towers' functions with no weights (they need none), the arrays are made after
it, and ANEBlocks.floats reads each tensor's own memory (identical values: parity unchanged to the
fifth decimal). Measured again, nothing to index: launch peak 4.5 GB for about a second (GPU mode's
own launch peak 3.5), at rest 2.27 GB (GPU 2.47); a fresh one-time build start to finish peaked at
3.09 GB and ended at 2.19. The second that remains is install-before-release: the GPU towers go only
once the programs serve, so no image ever finds neither.

## Neural Engine mode under stress: where the work really runs (2026-10-23)

Han, before sleeping: stress and UI-test the Neural Engine mode, the switch to the GPU and back, and
check through the UI, MCP, the CLI and REST that the work really runs on the unit the mode claims;
fix what breaks; record energy and speed for Nano and Small on both units, the paper's table.

HOW "REALLY RUNS" IS MEASURED. Per process, not from the code and not from system power: a pid's
GPU time is the `AppUsage` accumulatedGPUTime of its `AGXDeviceUserClient` records in `ioreg` (what
Activity Monitor reads), sampled every second or two; system power by unit (IOReport, `powerlog
--stream`) for the energy, since the Neural Engine has no per-process figure and this instance is
the only thing using it. Each usage record is counted ONCE: child nodes repeat the creator line, and
summing per line read 9.7 s of GPU for a launch that used 1.35 s. Harness: Tools/ane/modestress
(an isolated instance indexes the eval bed from empty on the Neural Engine, the UI searches, finds
similar and maps a folder through the perf script, REST, MCP search and tag_image and the CLI are
loaded for 45 s, files are added; then the switch to the GPU and the same; then back).

WHAT STILL RAN ON THE GPU IN NEURAL ENGINE MODE (0.19.0), and what changed:

  - SEARCH ITSELF. The store scores on the GPU (base and delta matmuls, masks, the one-bit funnel's
    Metal kernels): 90 ms of GPU per ~100 served searches on the eval bed, and on a million-chunk
    store a few ms a query. Now the store's queue runs its MLX on the CPU in this mode (OmniCompute,
    ComputeQueue), and the one-bit tier's two Metal kernels have a CPU form - the same popcount
    arithmetic in the same order, rows across the cores - with identical rankings and scores in
    every resident form (OffGPUSearchTests: full precision, one-bit, 3-bit; plain and kind-filtered;
    a counter proves the CPU form ran). mlx-swift reads its default device once (a task-local's
    initial value), so `Device.setDefault` cannot move later work: the scope is the queue.
    Cost: MLX's CPU scans 100k x 768 bf16 in ~2.4 ms against 0.6 on the GPU, 1M in ~24 against 3.
  - THE FOLDER MAP: on the CPU in this mode, its force epochs uncompiled (below).
  - LAUNCH: 0.19.0 loaded the engine, self-tested the GPU's media path (six image and audio forwards)
    and warmed the GPU text kernels before applying the mode - the GPU at 85 W through those seconds
    (system power; the per-process figure taken then was the double-counted one). The media test
    is skipped when the towers are about to go to the Neural Engine (recoverMediaPath still backs
    it), the text warm-up too; the store's warm search is on the CPU already.
  - INDEXING BEFORE THE PROGRAMS WERE READY. The launch pass started at once and embedded on the GPU
    until the Neural Engine took over (6-7 s; minutes during a one-time build). Indexing now STANDS
    DOWN while the Neural Engine prepares, as it does for an OCR run: the pass, catch-up, watcher
    drain and tag backfill wait, Settings > Storage says "Waiting for the Neural Engine (ANE)",
    list_sources and file_status say so to an agent, and all of it resumes when the programs are
    ready (or on the GPU if they cannot be). A search meanwhile still embeds its query on the GPU.
  - THE TAG LABEL CACHE (25k words, once per index) was built on the GPU before the switch: 1.3 s of
    GPU of the 1.37 s a launch still used once the media test was gone. It now waits for the Neural
    Engine: 69.9 s on Nano's, 252.9 s on Small's, once. A launch is down to 27-44 ms of GPU.

  NEVER A COMPILED MLX GRAPH ON THE CPU IN THE APP. The first try scoped the engine's GPU gate to the
  CPU in this mode; the model-stamp probe (the backbone's compiled B==1 forward) then ran on the CPU,
  where MLX builds the graph's kernels as a C++ library and dlopens it - refused for the hardened,
  signed app ("Could not load C++ shared library"), and the app was gone. Tests and tools are not
  hardened and never saw it. The gate is as it was; the stamp probe, one text forward a launch, is
  the encoders' only GPU work in this mode. The folder map's force epoch is compiled, so on the CPU
  it runs the same epoch uncompiled (bit-identical by construction, projbench's digest).

RESULTS, the fixed build, the instance's own GPU time per phase (eval bed, 226 files):

    phase                         Nano                 Small
    launch to Neural Engine ready 27 ms               105 ms
    indexing from empty           8.7 ms in 177 s      16 ms in 894 s
    UI search, similar, map       1.3 ms               1.4 ms
    REST + MCP + CLI, 45 s        0 ms                 0 ms
    files added and indexed       0 ms                 0 ms
    -- switched to the GPU --     82-198 ms a phase    188-6,361 ms a phase (tag recompute)
    -- back to the Neural Engine  0 ms in every phase  0 ms in every phase

  The milliseconds left are the window's own drawing. Every served request answered: Nano 465
  searches and 153 tag_image, Small 255 and 68, no failure, no empty answer; every added file
  indexed in every mode (40/40 x 3); no fallback to the GPU. The ANE drew 4.6 W (Nano) and 3.5 W
  (Small) while indexing. Peak footprint 4.8 GB (Nano, label cache and indexing at once), 6.0 GB
  (Small); 7.9 GB for a moment in Small's switch back to the GPU (the engine reloads beside the old).

ALSO FOUND BY THE STRESS RUN:
  - The update prompt was `runModal()` at launch: with 0.19.0 published, an instance sat in the modal
    loop and its launch pass never started (no crawl in 3 minutes). It is a sheet on the window now,
    or the alert's own non-modal window when there is none; indexing goes on underneath.
  - tag_image and ocr judged paths against the `omni.roots` default, which an isolated run never
    writes: every file "outside the indexed folders". They read the app's live folder list now
    (IndexedRoots, set where the roots are derived).
  - The perf script's `waitfile` waited 2 minutes at most; an hour now.

SEARCH ON THE CPU, AND WHAT IT COST. The first benchmark with the store on the CPU (Nano, the
million-chunk store) read a text query at 68 ms p50 against 3.9 on the GPU: the exact bf16 scan, MLX's
CPU matmul. The one-bit funnel's CPU form beat that scan at every rung of the same benchmark's ladder
(1.64x at 125k rows, 4.75x at 1M, 7.1x at 2M), where on this GPU it only wins past 2M - so on the
CPU the funnel takes over from 125k rows (VectorStore.cpuCrossoverRows), and a change of unit
rebuilds the store's resident form in the background (computeUnitChanged, warmed as at launch).
Text query 68 -> 15.7 ms, filtered 75 -> 10.0, find similar 63 -> 14.9, a search with nothing else
running 63 -> 7.2; a search WHILE INDEXING 15.6 ms on the Neural Engine against 67 on the GPU, where
the query waits behind the indexer. The memory at rest fell with it (the funnel holds 96 bytes a row
on the CPU, the exact base 1,536): 5.6 GB against the GPU mode's 9.1.

A BENCHMARK BUG FOR SMALL: the shared million-chunk store was built at a fixed 768 dimensions and
the query rows search it with the engine's own query vectors, Small's 1,024: every such search was a
dimension mismatch answered empty at once, and Small's text, filtered, filename and while-indexing
rows read 0.01 ms since the first Small run (this morning's too). The store is built at the model's
width now (PaperCaseCatalog.specs(modelDim:)); Nano's store is unchanged.

GPU USE OUTSIDE THE BENCHMARK'S OWN INSTRUMENTS (its clock probe, a 0.3 s GPU attention run after
every case; the simulated GPU app; the attention curve; the canary), per arm: Nano GPU 131 s, Nano
ANE 2.1 s; Small GPU 285 s, Small ANE 4.5 s - in both Neural Engine arms what the clock probes alone
take (~4.4 s). The driver books a client's GPU time seconds late (the attention curve's 3.7 s showed
in the next case, prune_fold, which run alone uses none), so an instrument's window is extended 8 s.

RETRIEVAL QUALITY (omni-verify eval, 440 queries, the bed indexed from scratch by each unit):
Nano MRR 0.892 on the Neural Engine, 0.890 on the GPU (R@1 0.84 / 0.83, R@10 0.99 both, absent-query
AUC 0.981 / 0.983); Small 0.930 / 0.933 (R@1 0.89 both; audio 0.693 / 0.760 over its 9 queries, the
fp16 drift on loud passages measured before, "all or nothing").

THE TABLE (omni-verify bench, full scale, M3 Ultra 512 GB, Nano's arms back to back, Small's back to
back; p50 ms unless a unit is given; system energy less an idle baseline, CPU 2.4 / GPU 0.35 / ANE 0 /
DRAM 2.8 W):

    row                                     Nano GPU   Nano ANE   Small GPU   Small ANE
    text indexing, tokens/s                 77,597     22,305     19,595      4,791
    index one image                         13.1       42.0       40.2        132
    whole pass, same files, s               7.3        27.0       29.1        130
    text query / filtered / find similar    3.9/3.8/3.8 15.7/10.0/14.9 6.6/6.4/6.4 18.7/11.6/16.8
    image / audio / video query             27/73/98   98/329/221 73/91/143   280/396/474
    search, nothing else running            4.2        7.2        5.5         10.9
    search while indexing                   67         15.6       41          18.9
    search with a GPU app running           7.0        19.1       10.3        22.7
    indexing lost, a GPU app running        18.0%      -0.6%      18.9%       -0.8%
    peak memory, every kind + search, MB    11,442     5,787      9,110       8,190
    at rest, model and index loaded, MB     9,092      5,580      6,838       7,571*
    GPU while indexing text (system), W     70.0       2.0        116.5       0.5
    ANE while indexing text, W              0          5.2        0           6.2
    energy per million tokens indexed, J    1,036      667        6,439       2,794
    whole run, wall and energy              14 min 28.9 kJ 21 min 16.4 kJ 15 min 52.8 kJ 29 min 23.4 kJ
    retrieval MRR, 440 queries              0.890      0.892      0.933       0.930

  * taken right after the run's last cases, while the Neural Engine functions they loaded still hold
    their working buffers (released after 2 minutes idle). The app itself, Small, at rest after
    indexing the HD clips (the long-sequence layer) and Documents: 4.20 GB on the Neural Engine, 4.25
    on the GPU.

TAGS OVER MCP, 2026-10-26 (`tag_image`, an isolated instance on the eval bed, 12 images: 9 screenshots of
1280x800, 3 photos of 512 px). Stored tags: 1 ms a call on either unit. Recompute (the image and 5
refinement crops, six tower passes): GPU p50 235 ms; ANE ~1,040 ms a screenshot (its 4,096-patch tower)
and ~485 ms a photo, steady from the second call (the first loads the sizes it needs, 3.5-7.7 s). The
ANE's cost is the vision attention at large sizes (index.md, "Queries per attention block"); index-time
tags score the one forward and have no crops, so only an agent's explicit recompute pays it. A call
that arrives while the label cache is still building says so ("tagging is unavailable ... or the
label cache is still building"); at launch that is ~4 s on Nano, before the first pass.

THE CLIPBOARD, 2026-10-26: an isolated instance with capture on, reading a NAMED pasteboard a harness
writes (`-omni.clipboard.pasteboard <name>`, launch argument only: a measured instance never reads what
the user copies; its clips go to its own scratch folder), `file_status` polled per clip. A copy to
searchable, p50: GPU text 488 ms, image 512 ms; Neural Engine text 485 ms, image 819 ms (the first of
each 2.1-2.4 s, the image size loading). ~400 ms of it is the capture itself, the 0.5 s poll and the
save, the same on either unit.
PHOTOS could not be measured in isolation: a copy re-signed with the Developer ID identity satisfies
the installed app's designated requirement but did not get its Photos grant ("no access"), and getting
one is a permission prompt, which is the user's to answer. Photos' assets embed through the image path
measured above on both units.

THE TABLE AGAIN, 2026-10-26 (after the render, history and image-carve work; same harness, the live
app beside it). Against the arms of 2026-10-23 07:00 (before the batched ANE text path; their Small
query rows are the dimension bug above and do not count):

    row                                  Nano GPU       Nano ANE       Small GPU      Small ANE
    text indexing, tokens/s              77,770 76,520  22,310 38,860  19,580 19,080  5,090 9,388
    index one image, ms                  13.4 13.2      42.0 38.6      46.0 37.7      130 118
    whole pass, same files, s            7.2 7.4        27.1 14.9      29.1 30.7      126 65
    text / filtered / similar, ms        3.6/3.7/3.7 -> 3.7/3.7/3.7    6.2/5.9/6.0 (table 6.6/6.4/6.4)
                                         ANE 3.7/3.8/3.8 -> 4.9/5.3/4.8 (search on the CPU)
    image / audio / video query, ms      27/72/80 -> 27/72/91   ANE 85/315/185 -> 77/296/184
                                         Small GPU 72/90/141 (table 73/91/143), ANE 256/371/431 -> 237/355/405
    search while indexing p50, ms        66 66          5.1 6.2        - 49           - 6.0
    at rest, model and index, MB         9,083 6,162    8,382 5,494    7,656 6,692    6,904 7,463

  Every row level or better, as the later ANE work predicts. Two cells looked otherwise and are not:
  Small GPU's search while indexing p95 658 ms has its slow queries in one round of four (56 and 42 of
  ~100 over 300 ms in round 2, almost none in the others) while other processes held 15.7% of the GPU
  (3% in the Nano arms); Small ANE's audio query p95 1.6 s holds a first-use compile of an audio size.
  The text path these cases index is untouched by this round's changes.

## The switch through the real UI, and the labels one call at a time (2026-10-23, night)

- WHAT RAN. UITests/ComputeUnitUITests through Scripts/compute-unit-ui.sh, inside one automation
  window (the password entered once; the window holds 24 h), on a renamed copy, a 27-file folder
  (text, PDFs, HEIC, voice memos, MP4): GPU to ANE to GPU to ANE from Settings; six flips a second
  apart; the switch during the first pass; one index opened on the ANE, the GPU, the ANE; the
  first-run card; the switch turned off during a cold build. 12 to 110 s a test. Nano twice: 12 of 12
  passed. Small: 4 of 5 (below). After the fixes, on the final build: Nano 6 of 6, Small 5 of 5 (the
  cold build left out: its compile outlives the test and holds the Mac's one compiler queue).
- WHERE IT RAN, per step (the copy's own GPU time every second, Tools/ane/modestress/uisteps.py):
  every search and indexing step in Neural Engine mode 0-3 ms (UI drawing); in GPU mode 0.7-8 s
  (indexing, the launch's media check). A count that falls is a GPU client closing (the towers let
  go), not negative work.
- THE ONE FAILURE: a fresh index opened straight into Neural Engine mode showed nothing for 93 s on
  Nano and over 240 s on Small. The launch pass waits for the tag vocabulary (`ensureTagger`: images
  tag on the way in, with no second embed), and in this mode its ~25k labels went to the ANE one
  prediction each: 2.8 ms a label on Nano (70 s), 10.4 ms on Small (253 s). It is once per model per
  install - a first install that chose the ANE, a model switch in that mode (which holds indexing
  stopped for it) - but then it is the first minute, or four, of Omni.
- THE FIX IS IN THE BACKEND, FOR EVERY CALLER: `ANETextBackend.encode(batch:)`.
  - A call per sequence paid Core ML's round trip every time. `predictions(from: MLBatchProvider)`
    takes the sequences of one length together, up to 1,024 tokens a call.
  - Small's program takes its causal mask whole (`cmask`, L x L) and its rotary tables as inputs,
    and every other op in it is per token, so short sequences share a call: a block-diagonal mask,
    positions restarting at 0 for each, the vector read from `hidden` at each one's last token (what
    `pooled` picks). Exact: a masked score is -30000, which the softmax sends to 0 in fp16. Nano's
    program takes one key mask for every query, so it cannot pack.
  - omni-verify anebatch (same programs, interleaved): 4,000 labels, Nano 10.97 -> 4.92 s, Small
    40.9 -> 2.12 s packed. The whole vocabulary: Nano 31.3 s (from ~70), Small 12.7 s (from 253).
    Worst cosine against one at a time 0.999996. Past 16 labels a call Nano gains nothing more (4.92 s
    at 16, 4.86 at 256): its L32 is compute-bound at 1.2 ms a label; a shorter length would need a new
    program and a rebuild on every Mac, not done.
  - THE LOCK. A batch holds the backend's lock about as long as one L512 call alone did (Nano 17 vs
    22 ms, Small 81 vs 80 ms), so a query waits no longer behind indexing than it did behind one long
    chunk. At 256 tokens a call Small's L256 and L512 batches were single calls again and gained
    nothing.
- INDEXING GAINS TOO (omni-verify bench --only index_text,store_build,search_while_indexing in
  Neural Engine mode, batching off and on interleaved, the switch removed after):

      row                                Nano off      Nano on              Small off    Small on
      text indexing, tokens/s            22,042 21,846 37,692 36,976 36,416 4,782 4,791  8,788 8,738 8,796
      search while indexing p50, ms      15.6 16.1     15.9 15.7 16.3       19.9 19.0    20.3 19.2 19.2
      ... p99, ms                        22.8 23.5     24.3 24.1 25.1       27.7 30.4    40.4 30.9 27.5
      ... max, ms                        94 40         820 51 27.5          68.7 39.9    49.6 34.9 31.8
      indexing lost to shaping           -0.4 0.0%     6.2 5.7 2.8%         2.0 1.6%     3.1 4.3 4.4%

  Text indexing on the Neural Engine +69% on Nano, +83% on Small. Small's first batched run had p99
  40.4 ms: NSLock is not fair, and the loop that had just let go won the lock straight back from a
  waiting query, batch after batch. A query (`encode(_ ids:)`) now counts itself waiting, and a batch
  loop lets it in before taking the lock again (`letQueriesIn`); the runs after it (Small's second
  and third, Nano's third) are level with batching off. The 820 ms was one search in Nano's first
  batched run and did not come back. Shaping (the indexer handing over to a query) costs 3-6% now:
  there is more indexing to give up.
- IN THE APP AFTER THE FIX, a fresh index opened in Neural Engine mode: the labels 31.4 s on Nano,
  13.1 s on Small (`[tags] label cache built`); the first result at 48.5 s (93 before) and 25.3 s
  (over 240).
- A RELOAD THE SWITCH BACK OVERTOOK. GPU mode after Neural Engine mode reloads the engine for its GPU
  towers (they were let go). Small's reload takes longer than a quick switch back: the second switch to
  the ANE ran on the engine in hand - correct, its programs are still the towers - but the reload,
  still running, would then swap in a second model, check it on the GPU and set the ANE up again, in
  Neural Engine mode. `reloadEngine(forGPUTowers:)` drops itself when the unit is the ANE again,
  before it loads and before it swaps. The second switch also logged "vision GPU, audio GPU" for
  towers that were on the ANE (it reported the towers it built, none); it reports where they are now.
  Small's second switch: 14.6 s -> 1.2 s.
- A HARNESS TRAP, NOT THE APP: the first Small round failed all three tests with the model never
  loading (footprint 48 MB, "model 0%"). The model was on /Volumes/han2tb, and the renamed copy
  (io.hanxiao.omni.chaos) has no removable-volume grant: macOS asked "OmniChaos would like to access
  files on a removable volume" and the app waited behind it. Left unanswered; the model copied to the
  internal disk.

## Search on the CPU, faster (2026-10-24)

Han: keep testing corner cases and pushing the Neural Engine's speed with no loss of quality, every
feature that works on the GPU working there, and any GPU win found on the way taken.

SEARCH IN NEURAL ENGINE MODE WAS MLX'S CPU BACKEND. The store's queue runs its MLX on the CPU in this
mode (OmniCompute), and MLX's CPU kernels are generic: on the benchmark's 946k-row store a search took
14-19 ms against 3.9 on the GPU. By phase (OMNI_SEARCH_TIMING=1):

    phase (946k rows, one-bit funnel)      MLX on the CPU   now
    one-bit scan                           3.8 ms           1.0   SIMD popcounts, 16 bytes a step
    top-C selection (C = 7,680)            5.3-10.5         0.9   on the host, two-level
    candidates' exact rescore              1.2              0.3   SIMD bf16 dot, the gather fused in
    best chunk per file                    1.7              1.2   candidates in slot order
    top K of the files                     0.4              0.1   unique keys, K picked then sorted

  - The scan is integer arithmetic (popcounts weighted by powers of two), so any order gives the
    Metal kernel's floats to the bit: alone, 3.4 -> 0.7 ms.
  - The selection keeps topCIndices' two-level argument over unique keys (the score's order high,
    the row low): exact, an equal score to the lower row. MLX's CPU partition over a million scores
    was most of the search.
  - The exact scan (full precision, under 125k rows) is OmniCompute.bf16Scores: bf16 rows against the
    query rounded to bf16, fp32 sums rounded to bf16, which is what MLX's bf16 matmul returns. On the
    CPU the host reducer beats MLX's scatter-reduce (6.3 -> 4.2 ms with MLX's matmul), so this mode
    takes it.
  - Candidates in slot order: each one reads arrays as long as the index (its vector, its rows, their
    files), and in partition order those were scattered misses. The GPU path takes it too.
  - TIES. The host reducer ordered equal scores by path, every other reducer by file id: the same
    files in a different order on the CPU (OffGPUSearchTests caught it at the 9th place), and at the
    K-th place its min-heap could keep either of two equal files. Every reducer orders ties by the
    lower file id now, the reference too (VectorStoreReducerTests).
  - Measured and reverted, no gain: the store's arrays hoisted into locals, a per-file slot table for
    the dictionary, a row visitor for the iterator (offers 1.4-2.1 ms whichever).

  omni-verify bench --only store_build,queries, the build before and after, interleaved, two rounds,
  p50 ms:

      row                    946k rows                                   46k rows (exact scan)
                             GPU before / after   ANE before / after     GPU before / after   ANE before / after
      text query, search     4.12 3.85 / 4.12 3.82  16.06 15.83 / 5.00 4.87   1.22 1.19 / 1.27 1.28  6.85 6.35 / 1.84 1.82
      filename query         4.34 4.21 / 4.51 4.25  14.58 14.37 / 5.15 5.11   1.38 1.50 / 1.49 1.43  6.48 6.08 / 1.91 1.93
      filtered query         3.97 3.84 / 3.91 3.99  10.07 10.17 / 5.31 5.22   1.14 1.20 / 1.14 1.06  6.77 6.81 / 1.54 1.43
      find similar           3.94 3.81 / 3.95 3.88  17.32 15.28 / 4.82 4.77   1.08 1.18 / 1.14 1.04  6.33 6.12 / 1.75 1.55
      identifier query       7.43 7.20 / 7.27 7.13  20.80 20.66 / 9.30 9.06   4.17 4.43 / 4.45 4.13  10.85 10.78 / 5.30 5.43

  A search on the CPU is now 1.2-1.4x the GPU's at a million rows and 1.4-1.6x at 46k, from 4x and 5x.
  GPU mode is level.


## The programs without their rotated copies, Nano's labels packed (2026-10-24)

A LEAD FROM THE SEARCH (Apple's "Deploying Transformers on the Apple Neural Engine": short sequences
are bound by the weights' bytes): every program carried a SECOND COPY of q's and k's projection, P W
with P the signed rotate-half per head, so RoPE needed no permutation in the graph - 11% of Nano's
text weights, 17% of Small's, two of a vision layer's six C x C matrices. As a grouped 1x1 conv of q
itself (one signed d x d permutation per head, a constant of the graph) the same values come out:

    function (anepair: the same function of both builds, the same random inputs)   before    after
    Nano text L32                                                                  2.70 ms   2.49   bit-identical
    Nano text L512                                                                 14.66     14.07  bit-identical
    Small text L32                                                                 10.34     9.25   bit-identical
    Small text L512                                                                75.3      71.7   bit-identical
    Nano vision layer, 1,024 patches (anehint, random inputs)                      4.50      4.20
    Nano vision layer, 5,120 patches                                               39.2      38.1

  The text programs bake their weights into convs, and a row of P W against x is a row of W against x,
  so their outputs are the same bits. The vision layer takes its weights as inputs to a matmul, and
  there the rotated copy did not come out of the ANE row for row: image vectors move in the fifth
  decimal (eval bed, 46 images, cosine to the GPU min / median: 0.99806 / 0.99914 -> 0.99816 /
  0.99912, photos 0.99730 / 0.99912 -> 0.99730 / 0.99907, screenshots 0.99681 / 0.99788 -> 0.99677 /
  0.99782). The new form rotates the values the reference rotates. Tag quality (tageval, COCO-150,
  mAP base / with crops at 0.8): GPU 0.647 / 0.697, the Neural Engine 0.649 / 0.692 (last night's
  programs 0.649 / 0.691). (aneengine's "tags agree" compares nothing when its tag cache does not
  exist - OmniTagger(cacheURL:) is nil then; give it a copy of a real one, tags-d768.cache: photos
  0.84-0.86 of the top tags agree with the GPU's, screenshots 0.69, near-ties like booked/bookings.)
  Small, the same 46 images: 0.99871 / 0.99912 -> 0.99876 / 0.99911, photos 0.99743 / 0.99928 ->
  0.99710 / 0.99931, screenshots 0.99392 / 0.99772 -> 0.99371 / 0.99781, video 0.99871 / 0.99897 ->
  0.99873 / 0.99904; an image 259 -> 243 ms, a screenshot 1,228 -> 1,132, a clip 437 -> 410
  (aneengine).
  The weight files the Mac writes (and the system holds): Nano 254.9 -> 226.6 MB, Small 1,058 -> 882.

NANO'S LABELS PACKED. Nano's program took one key mask for every query, so short sequences could not
share a call; its shortest length (L32) takes a whole (L, L) mask now (`cmask`, as Small's every
length), as fast (2.49 vs 2.49 ms), and the backend packs every function that takes one, bidirectional
blocks for Nano. Longer lengths keep the key mask: a whole one at L2048 is read once per head and
layer (~1 GB a call). The tag vocabulary on the Neural Engine, Nano: 4,000 labels 4.92 -> 0.64 s,
all 25,465 31.3 -> 4.0 s, worst cosine to one at a time 0.999997.

A BATCH SOMEONE WAITS ON WAITED OUT INDEXING. Only a single query counted itself waiting; a served
search's passage windows go as a batch, and an indexing loop won the backend's lock back from it
batch after batch: 16 windows beside indexing (anebatch) p50 528 ms. `encode(batch:urgent:)` counts
such a batch waiting (queries' and served passages', where the GPU path takes the high-priority
gate): p50 24-28 ms, p90 31.

THE TOKENIZER CUTS EVERY TEXT AT 512 TOKENS (both models' tokenizer.json: truncation max_length 512).
So the text paths past 512 tokens only ever see media, and a long document sent to /v1/embeddings is
embedded from its first 512 tokens in either mode - not changed here.

ONE REBUILD. Every program a Mac compiled changes, so the stamp (aneProgramsKey) runs the one-time
build again on the first launch in Neural Engine mode: Nano text 115 s, layers 86 s, vision 195 s,
audio 2.5 s (as before); Small 1,010 s (text 579, layers 139, vision 293). The build before, Small, on
a fresh cache the same afternoon: text 615 s, layers 154 (vision 66: most of its functions were
already compiled at that path), function for function the same (L2048 304 vs 303 s, L512 55 vs 55).
Everything that belonged in the programs is in this one. The update in the app (the Release build,
an isolated instance in Neural Engine mode on a copy of last version's prepared cache, Nano, the
corpus indexed first on the GPU): the weights written again (the old ones' SHA is not the recipe's),
every function compiled, the Neural Engine serving at 396 s; a served search every 2 s answered 219
times, none empty, through the whole build.

A COMPILED FUNCTION IS KEPT BY ITS PROGRAM'S PATH. The tower and layer programs loaded from inside
the app's bundle; the same program copied to another path loaded in 8.5 s (a compile) against 0.4.
An app moved after its one-time build, or run from Downloads (macOS translocates it to a new path
every launch), compiled every tower function again on first use - a photo-size image ~17 s - while
the build's stamp said nothing was left to do; the benchmark found it as one video query at 11.8 s.
Copies at a new path compiled 3 times of 3 (3.1, 8.5, 8.7 s); new contents at the same path compiled
the new program (3.1 s), so an update never runs a stale one. (One copy of the old program did load
at once: the key is not the path alone. It does not matter here.)
  - THE STAMP WAS NOT ENOUGH EITHER. A prepared cache that reaches a Mac some other way (Migration
    Assistant, a restore, a copied folder: the stress harness's copy) or that the system purged has
    the stamp and none of the compiled forms: an instance on such a copy said "ready" in 12.8 s and
    then compiled during its first indexing pass - L2048 55 s, L1024 21 s, a vision size 18.6 s,
    each waited out by the file that needed it. The shortest text length is now loaded before the
    stamp is believed: from its compiled form 0.3-1 s, compiled 6 s (Nano) to 24 s (Small); past 3 s
    the build runs. Controls (aneengine, Nano): a copy of a prepared cache at a new path rebuilt (L32
    6.3 s, the build 382 s), the same copy run again was ready in 2.3 s with no build. And the
    canary caught the purge in the wild: the tests' prepared cache, used in place all day, had lost
    its compiled forms by the evening (L32 6.2 s, after a day of compiling every program several
    times over) and rebuilt, where it would have compiled function by function inside a pass.
  - WHERE THEY ARE: ~/Library/Caches/<bundle id>/com.apple.e5rt.e5bundlecache, one per app (Omni,
    the renamed copy, omni-verify, the test runner each have their own: 10 GB for omni-verify after
    this day). So a compiled form is the app's, not the program's - the renamed copy rebuilt on a
    cache omni-verify had just compiled at that very path (the canary: L32 6.0 s, the build 402 s,
    then all six ComputeUnitUITests passed) - and it lives in Caches, which macOS clears when the
    disk runs low. The canary is the only check that sees either.
The programs are copied into the Neural Engine cache now (ANEBlocks.settled, once per content) and
loaded from there, as the text program always was: first run 9 functions 12.1 s (compiling at the
new path), the next 1.8 s, none over 0.3.

THE BENCHMARK, Nano, the programs before (the build before, its warm cache) and after, interleaved,
two rounds:

    row                                  before            after
    text indexing, tokens/s              37,247 37,348     38,646 38,545
    index one image, p50 ms              42.7 42.1         40.3 40.1
    image query, p50 ms                  97.2 97.1         80.4 81.4
    audio query, p50 ms                  328 330           317 317    (audio's program unchanged)
    video query, p50 ms                  201 205           205 194
    search while indexing, p50 / p99 ms  15.6/39.2 15.5/21.2  5.8/8.3 5.8/8.7   (and the CPU search)

  Small, the same:

    row                                  before            after
    text indexing, tokens/s              8,771 8,654       9,090 9,096
    index one image, p50 ms              133.1 134.4       125.2 124.5
    a text query not cached (p99), ms    11.4 11.3         10.0 10.6
    image query, p50 ms                  282 293           260 258
    video query, p50 ms                  460 472           432 437
    audio query, p50 ms                  396 406           391 385
    search while indexing, p50 / p99 ms  20.2/185 18.8/30.9  6.7/49.8 6.1/16.1

CORE ML'S OWN KNOBS, measured (anehint, one function, interleaved, the same random inputs, outputs
identical): `optimizationHints.specializationStrategy = .fastPrediction` recompiles every function
(Nano L32 7 s, L512 15 s, Small L32 30 s) and is Nano L32 -1%, Nano L512 +5.5% (slower), Small L32
-1.2%: not taken. Preallocated outputs (`outputBackings`) save ~60 us a call (Nano L32 2.66 -> 2.59
ms): not worth the code.

THE TOWERS' WEIGHT MATRICES IN IOSURFACES. Every block call passed the layer's weights as ordinary
arrays, which Core ML copies for the Neural Engine each time; one-channel fp16 pixel buffers it reads
in place (ANEBlocks.array). Per call (anepar, ANE_IOSURFACE, two rounds): a vision layer at 1,024
patches 4.2 -> 4.0 ms, at 5,120 37.7 -> 37.0, an audio block 8.7 -> 8.0. The vectors are the same to
the fifth decimal on every set above. The benchmark, Nano, before and after interleaved: index one
image 40.0 40.1 -> 38.5 38.3 ms, an image query 80.3 80.2 -> 77.3 76.3, an audio query 316.5 316.2 ->
296.8 298.3, a video query 195.8 194.0 -> 197.8 205.4 (its long sequences' layers read their weights
from the mapped program file, unchanged). Last night's 1.6 -> 1.4 ms at 256 patches was the same
effect, read then as too small to be the fix; at every size it is a few percent for no cost.

TAG SCORES ON THE CPU in this mode (MLX's CPU matmul of an image's rows against the 25,465 labels,
OmniTagger.scoreGraph): 256 rows 5.5 ms, 1,024 10.8, 1,280 13.1 (aneengine, a real label cache).


THE LONGEST BAKED LENGTH IS AN IMAGE'S, NOT TEXT'S. Text stops at 512 tokens (the tokenizer), so the
baked L1024 and L2048 ran only media: an image is at most 5,120 patches, 1,280 tokens and the
wrapper's, and a photo went to L2048 padded by 37%. L1344 instead (anepar, zero inputs): Nano 95.2
-> 52.6 ms a call, Small 400 -> 250; its compile 55 -> 36 s, 303 -> 187. Sequences past 1,344 are a
small video's slices and go to the layer program, which gets a 2,048 bucket (ANEModeTests: a clip
in that range, at parity, nothing to the GPU). Phone-size images (4032 x 3024, generated; the bed's
own never pass 4,096 patches) through the engine, Nano, interleaved: 608 610 -> 565 566 ms, the same
vectors to the fifth decimal; on Small the backbone's share is 400 -> 250 ms of ~1.66 s, the tower
the rest (24 layers x 52.6 ms at 5,120 patches). The benchmark's own image rows do not reach it
(38.7 38.4 -> 38.4 38.2 ms); its video query 195.9 203.3 -> 190.2 187.6.
  - The text program's weights are the same for any set of lengths (the recipes did not change), and
    the compiled program was reused by its weights' hash alone: a new graph would have run the old
    compiled one, whose functions are not the ones asked for. The stamp is the weights' hash and the
    graph's now.

THE TOKENIZER CUTS EVERY TEXT AT 512 TOKENS, and stays so (Han, 2026-10-24: "if it's always like this
then I guess it's fine"). Both checkpoints' tokenizer.json carry truncation max_length 512 and the
app's tokenizer (swift-tokenizers over the Rust `tokenizers`) applies it, so a chunk is embedded to its
512th token, in either mode, as since the first release; the models take 8,192 (Nano) and 32,768
(Small). Chunks are cut by characters (target 1,800, up to 4,000), and code, data and CJK text run
past it: `omni-verify chunkdump` (the indexer's extraction and cutter) and Tools/eval/chunktokens.py
(the same tokenizer without the cut) - a random 50k of 2.86M chunks of a real ~/Documents: Nano 40% of
chunks past 512, 20% of all chunk text never embedded (Small 42% / 26%); the eval bed 52% / 32%; a
Chinese 1,800-character chunk 30% embedded on Nano, 49% on Small. Measured, not changed.

## The one-time build, ready per kind (2026-10-24)

Han asked whether the build's minutes were new and optimal. Not new: since 0.19.0 every function compiled
up front (Nano 369 s now: text 91, the long-sequence layers 92, vision 173, audio 1), and nothing moved
until all of it was in. Not optimal: 45% of it is video's alone (the layer program, and the vision sizes
past a photo's 5,120 patches: 7,296 27.6 s, 8,192 46.7 s), compiled for every Mac with or without a
video, and text - what most of an index is - waited for all of it. Han: ready per kind.

THREE PHASES, EACH MOVED OVER AS IT IS IN (OmniEngine.NeuralEnginePhase): TEXT, the lengths text reaches
(the tokenizer stops at 512: L32 ... L512; Nano 34 s of compile); MEDIA, the backbone's longer lengths
(an image is at most 1,344 tokens), the image sizes up to 5,120 and the recordings' - then the towers'
programs replace their GPU copies; VIDEO, the rest. The stamp is written after the last. Indexing waits
for the text phase only; a pass leaves the kinds not yet in (OmniEngine.deferredKinds ->
Indexer.deferredKinds: images, recordings and video, then video; a scanned PDF counts as an image) -
seen, so the sweep keeps what is indexed, and not embedded, so nothing runs on the GPU - and each later
phase starts the pass that takes them (`restartAfterPause` when one is running). The tag backfill waits
for images. DeferredKindsTests: a deferred image is not indexed, an indexed one is not swept away, the
watcher's path leaves it too, and the pass after the phase takes it.

A FUNCTION'S LOAD WAS HELD UNDER ITS PROGRAM'S LOCK, a compile included: with the build compiling
L1024 and L1344 beside a text phase already serving, every call to the loaded L32 waited 58 s (the tag
labels 4 s -> 61.9 s), and images waited out the video sizes the same way. Loads run outside it now;
callers of one function wait for its load.

In the app (Release, isolated instance, Nano, an empty program cache, the 27-file test corpus): text on
the Neural Engine at 40.6 s, the label vocabulary 4.1 s, the first text results 71 s after launch (at
~410 s before: the whole build, then the pass); images and recordings at 210 s (the GPU towers released
then), their pass 97 s (a lecture recording ~56 s of it); video at 398 s, its 3 files in 8 s. The
instance's own GPU time after its model load: 267 ms. The build's total is as before.

## Agents' second searches (2026-10-25)

Every agent turn that called Omni: the dataroom harness (42 turns, open-weights models), openclaw (67
turns in 45 sessions, 2026-09-22..10-25, Opus 5/5.5; its sessions are in
`~/.openclaw/agents/*/agent/openclaw-agent.sqlite` since 09-07, `transcript_events`), and Omni's own
`~/Library/Logs/Omni/serving.log`, which records every served request with its server-side ms (800
searches since 10-11). Of 107 turns, the first search was followed by grep/find 38 times, another
search 28, opening a hit 22.

- TIMEOUTS ENDED BY 0.16: every 60 s timeout is on or before 10-13; 0 in ~186 searches since. But the
  live app's served searches are slow server-side, which no benchmark here reproduces (served p50
  36 ms in `querylat`): p50 0.2-0.7 s on 10-15..10-19, 10.5 s on 10-20 (0.17.3), 18.8 s text and
  14.6 s image on 10-24 (0.18.1), a burst's first search often the slowest. The live app was still
  0.18.1 on 10-25 (up since 10-21 22:39, 98% CPU, footprint 15 GB). Not explained yet; the next
  measurement is the same log after updating, then an isolated instance with agent logs appended into
  an indexed folder and `OMNI_SEARCH_TIMING=1`.
- TRANSCRIPTS ARE 46% (harness) AND 40% (openclaw) OF THE TOP 5, but only the harness complains (47 of
  147 rounds against 2 of 99): its grounding task forbids derived sources (sitroom `NOT_SOURCES`),
  while openclaw reads old sessions as its memory and finds things only they hold. One more reason not
  to demote them by default. `exclude_folders` (0.18.0) was used in 7 harness searches, all one run,
  and that run took it from the line under the results (`poolSummary`, 0.18.0: "Top 30:
  jina-dataroom-harness/runs 14, ..."), excluding `runs` next and later scoping to `backup` after
  ".openclaw/agents 23". 27 searches in the traces carried that line; no openclaw search did (all were
  before 10-21).
- EXACT STRINGS FALL BACK TO GREP: person names, amounts and file names, where the top hits were a
  transcript or another run's query.txt with the same words; quoting does the exact match ("DFlash2")
  but 2 of 58 retries quoted. Retries were mostly rewordings (32 of 58); shortened ones ended in grep
  9 of 14.
- NOT OMNI: openclaw's secret redaction masks any long run of letters, digits and slashes (first 5 +
  "…" + last 4), so `/Users/hanxiao/Downloads/hanxiao2013icdm-paper.pdf` reached the model as
  `/Users…icdm-paper.pdf` (8 of 491 result lines; mdfind output too).

## Decks and workbooks (2026-10-27)

`.pptx`, `.xlsx`, `.xls` and `.numbers` were in no FileExtractor kind list, so the crawl skipped them:
not searchable, not even by name. Spotlight on this Mac: 46 `.xlsx`, 10 `.xls`, 8 `.pptx`; the one
`.numbers` is an empty folder under ~/Library/Application Scripts, and the 48 `.key` it counts as
Keynote are PEM keys (IWorkText reads none of them, as before). Han's design: every page two chunks,
its words on the text tower and its picture on the image tower; store and scoring as they are. This
round: `.pptx`, `.xlsx`, `.numbers` (Han); not `.xls` (binary BIFF, a reader of its own) and not the
pictures inside Word, Pages and Keynote files (rows existing indexes hold: a migration).

- THE WORDS (OfficeDocument): Office Open XML read with IWorkText's zip reader and Foundation's
  XMLParser, only the parts that hold words. A deck's slides in `p:sldIdLst` order, a paragraph a
  line, speaker notes through each slide's relationships after its words; slide number, date and
  header placeholders left out. A workbook's sheets in workbook order, inflated one at a time, cells
  as the sheet shows them: shared and inline strings (phonetic runs left out), booleans, errors,
  formula results, numbers to 15 significant digits (0.30000000000000004 reads 0.3) and dates by
  their number format (built-in 14-22 and 45-47, or a code with d/m/y/h outside quotes and brackets;
  the 1900 system's phantom 29 February kept). 2 MB of text at most, as every extraction.
  A Numbers document's tables live in IWA tiles IWorkText does not read; its words come from Quick
  Look's preview, which draws each sheet as a PDF, rebuilt row by row from where PDFKit finds its
  lines (PDFKit's own string reads a table column by column: "Cabinets Countertop ... 4200 1800").
- THE PIECES (Indexer.documentPieces): a slide cut as converted text is, at "Slide 3"; a sheet cut
  by ROWS, every piece opening with the sheet's name and its header row, a row a line with " | "
  between cells, at the cells it holds: "Guests A12:E21". read_file reads a deck or a workbook a
  page (slide, sheet) at a time, a sheet from a row on with `line` (under its name and header; the
  reply's next call names the sheet and the row), and an exact phrase in one is found at the page
  read_file takes.
- THE PICTURES (DocumentPictures, Sources/OmniPages): the one public Quick Look API that draws,
  QLThumbnailGenerator, stops at the first page (it does draw it: 960x540 for a deck whose own
  thumbnail is 384x216). `qlmanage -p -o` writes the whole preview out: a deck as one HTML page with
  a `div.slide` per slide, a workbook as an HTML page per sheet, a Numbers document as a PDF per
  sheet. WebKit draws the deck's slides offscreen; it cannot open a .pptx or .xlsx itself ("Frame
  load interrupted"). WebKit wants a main thread with a run loop, so the drawing is its own process,
  `omni-pages` in Contents/Helpers (the indexer and the command line tools have no main thread to
  lend; the app's is the UI's): the preview's scripts off, nothing but its own files loaded (a
  content rule blocks every other URL), two drawings at a time, 120 s at most, PNGs in a folder that
  goes with the item. Its window is one slide's size (at most 4,096 points a side) and scrolls to
  each slide: drawn first in a window as tall as the deck, 200 slides made it ~110,000 points, past
  the largest texture WindowServer makes (16,384), and a tool that captures every window takes
  WindowServer down on such a window. That is how this Mac's GUI session ended at 04:13 on
  2026-10-27, though not on ours: `peekaboo` (another agent's screenshot tool) asked ScreenCaptureKit
  for a window list holding another process's 30,000 x 30,000-point window at (-15000, -15000), and
  WindowServer aborted in `create_iosurface_for_window_list` on its texture descriptor. The scrolled
  drawing is pixel-identical to the tall one (a 20-slide deck and a real 4-slide deck, every slide,
  the last ones that cannot scroll to the top included). Measured: 200 slides 2.8 s (80 MB, 30 MB
  of PNGs), a 4-5 slide deck 0.43-0.52 s, a 2-sheet Numbers document 0.6-0.8 s; slide 1 within
  ~1.5/255 per channel of Quick Look's own thumbnail. A slide's picture is a chunk of kind 'scan' (the Text
  toggle's, the media scale) at the slide's locator, streamed with a scanned PDF's pages through one
  loop (embedPagePictures), keyed by what the tower sees: a deck saved again with its slides as they
  were embeds no picture again (4 -> 0, OfficeDocumentTests). In Neural Engine mode a deck waits for
  the image kind, as a scan does. A hit on a slide's picture shows as the document, at "Slide 3".
  Not drawn: a deck Quick Look has no preview for (python-pptx decks with speaker notes: "TCMessage
  Exception"), which is indexed by its words. A workbook's preview draws a chart as an empty box.
  A 2X SCREEN DREW EVERY SLIDE AT TWICE THE SIZE ASKED (fixed in 0.20.6): `snapshotWidth` is in
  points and the picture comes back at the window's backing scale, so 800 came back 1600 and the
  indexer's 1568 as 2880 x 2160 on any Retina screen. Found when OfficeDocumentTests failed once
  this Mac's display ran at 2x (2026-11-25); the measurements above were taken at 1x. The width is
  divided by the window's scale now: 800 x 600 and 1440 x 1080 for a 720 x 540-point slide.
- THE EVAL: bed `eval-bed-2` (/Volumes/han2tb/omni-eval-2): three decks (one German), four workbooks
  (a guest list with one name among 37 rows, a car loan, a 700-row inventory with one needle row, a
  rainfall chart) and two Numbers documents, from `Tools/eval/office.py` (committed in
  Tools/eval/office, copied by evalbed), 20 queries: `deck` 7 (words on a slide), `deck-pic` 3 (a
  picture-only slide showing a built-in picture nothing else in the bed shows: an archery target, a
  white rose beside the bed's red one, a yin-yang), `sheet` 7, `numbers` 3; places `@s3` and
  `@cGuests:21`. Three arms on fresh indexes, MRR (Nano / Small):

      tag (n)          no pictures      slides only      slides and sheets
      deck (7)         1.000 / 1.000    1.000 / 1.000    1.000 / 1.000
      deck-pic (3)     0.000 / 0.000    1.000 / 1.000    1.000 / 1.000
      sheet (7)        0.857 / 0.857    0.857 / 0.857    0.714 / 0.714
      numbers (3)      0.667 / 1.000    0.667 / 1.000    1.000 / 1.000
      image (13)       0.774 / 0.949    0.771 / 0.910    0.766 / 0.910
      ALL (145)        0.876 / 0.907    0.896 / 0.925    0.899 / 0.918

  SLIDES ONLY ship (FileExtractor.slideExtensions). A sheet's picture is a picture of its cells: on
  the media scale it outranked its own cells' piece, and the hit lost its row ("Guests" for "which
  table is Priya Raman sitting at", not "Guests A1:E38"); on Small it found nothing the cells did
  not, and it joined weak image queries' top 3 (the guest list for "sunflower" in Korean). Its one
  win was Nano telling the chess club's two sheets apart. The price of slide pictures is that a
  slide's picture is a picture: "yellow flower" ranks the white-rose slide first on Small (was the
  daisy), and a title slide joins the weak multilingual image queries. The arm switch is retired.
- IN THE APP (isolated instances, Nano; this Mac's own Omni at 100-260% CPU throughout, catching up
  after a restart): the build before indexed the folder's 20 notes and skipped its 11 decks and
  workbooks (dated January, older than any pass); this build on the same index took all 11 and left
  the 20 unchanged. Fresh index, GPU: 31 files in 22.4 s; a 4-5 slide deck embedded in 0.30-0.37 s
  (its words and pictures), 200 slides in 14.4 s (72 ms a slide; the same 200 pictures as photos
  through `imgindex`, 109 ms each: a slide's picture costs what a 1.3 MP photo costs). Neural Engine:
  a 4-5 slide deck 1.2-1.5 s, 200 slides 61-69 s (~300 ms a slide), the first deck 38 s while the
  vision programs compiled; with the image kind not in yet the decks waited and came in with a later
  pass (302 s after a cold launch, 206 s warm). The same top answer for six queries on both units
  (the yin-yang at Slide 3, Priya at "Guests A1:E38", SKU-48213 at "Stock A481:D528"). No main-thread
  block over 100 ms in any run (hangwatch's positive control, block:cpu:450, read 478 ms); peak
  footprint 2.7-4.1 GB.
- A SHEET'S PIECE IS A QUARTER OF A CHUNK (450 characters at the default 1,800). Cut at a whole
  chunk, a piece held ~48 rows, and one row among them was outvoted: "titanium camping kettle bin
  location" missed its place on both models. The inventory got three more items named once among
  its 700 look-alike parts (a ship's bell, a tripod, a dutch oven; `sheet` 10 queries, the bed 148),
  and the piece size was the one change, on fresh indexes (MRR, `sheet` / ALL):

      piece            1,800            900              450
      Nano             0.750 / 0.892    0.900 / 0.902    1.000 / 0.909
      Small            0.800 / 0.923    1.000 / 0.936    1.000 / 0.933

  Every other tag the same, but for one Korean voice-memo query on Small at 450 (rank 1 -> 2, a
  near tie between two recordings). A hit names about ten rows ("Stock A508:D518"). The cost, on
  this Mac's 33 workbooks (771k characters of cells): ~2,000 pieces, not ~500, and ~10% more text
  embedded (the header repeated). Narrowing a hit to its one row was not built: the piece already
  names ten rows, and read_file starts a sheet at the first of them.
- LEFT: `.xls`, pictures inside Word, Pages and Keynote files, and workbook charts are not done.

## PDF pages as pictures, PDF tables and CSV tables measured (2026-10-27)

After the decks, Han asked whether a PDF should get pictures as slides do. A PDF was either read
for its text or, below 8 characters a page on average, embedded as page pictures (a scan) - never
both. So a scanned page inside a text PDF (a signed page added to a contract) was in no chunk at
all, and a page that is mostly a photo or a chart was found only by its caption.

- WHICH PAGES (PDFPagePictures): on this Mac's 1,678 PDFs, 485 have a text layer (6,135 pages) and
  1,193 are scans (1,826 pages). In the text PDFs, 20 pages have no text of their own (in 9 files)
  and 220 draw images over 30% of the page (in 59 files). The images' share is read from the content
  stream (each image XObject through the transform in force where it is drawn; nothing decoded or
  rendered): 0.15 ms a page p50, 1.9 s for all 7,950 pages. A logo in a letterhead is not a picture
  page.
- THE EVAL (eval-bed-2, three PDFs added: a newsletter whose page 2 is a photo of an American
  football with a caption that does not name it, a flyer whose page 2 is a lipstick print, a
  boathouse lease whose page 2 is a scanned signed extension; tag `pdf-figure`, 3 queries, the bed
  151), fresh indexes, MRR (`pdf-figure` / ALL):

      pictures         none             the pages the text does not carry    every page
      Nano             0.029 / 0.888    1.000 / 0.900                        0.667 / 0.887
      Small            0.024 / 0.915    1.000 / 0.931                        0.667 / 0.918

  Every other tag the same with the chosen pages, but for two queries: "lease agreement" and "pdf of
  the lease agreement" rank the new boathouse lease's scanned page first and the bed's lease .docx
  second - both are leases, and neither query names the boathouse. Every page pictured hurt words:
  the bread page's picture outranked the sourdough notes for "75 percent hydration dough", a
  boathouse page the sailing log for "the boat engine broke down", and the lease page's picture fell
  behind its own page 1. The arm switch is retired.
- THE PATHS, one selection and one embed (pictureChunks, which decks use too), three ways in: a
  short PDF in the main pass as a deck is (the words, then the pictures at "Page N", kind scan); a
  long PDF in its turns, each turn's pages with it; and the enrichment, for a PDF indexed before
  pictures (text PDFs' ledger keys carry `|f1`, scope s3: each text PDF is looked at once, nothing
  else is redone) and for one whose pictures waited. In Neural Engine mode a PDF's words do not
  wait for its pictures: stored at once, the pictures added at the end of the first pass after the
  image kind is in (`picturesWaiting` keeps the phase armed). A picture already stored under its key
  is not embedded again; the words a PDF had are kept as they were (PDFPagePicturesTests: no text
  embedded again on an index from before). A hit on a picture shows "Scanned page 2", as a scan's.
- IN THE APP, AN INDEX FROM BEFORE (isolated instances, Nano, GPU; clones of this Mac's 485 text
  PDFs and 100 of its scans): 0.19.6 indexed them in 146 s. This build on a clone of that index
  re-read nothing (585 unchanged), visited exactly the 485 text PDFs once (no scan), and added 240
  page pictures in 65 files in 50 s (14.0 s of GPU); all 10,089 text chunks the same (file, key,
  locator). A search every 0.5 s throughout: p50 5.2 ms, p90 36 ms, max 53 ms during the pass (p50
  4.9 ms outside it); no main-thread block over 100 ms (hangwatch at 100 ms); peak footprint 3.7 GB.
  This Mac's own Omni at 96-189% CPU and up to 63% of the GPU that evening.
  UNDER KILL (2026-10-28): the same upgrade SIGKILLed at 12, 20 and 15 s into three launches, each
  during the pass: storeaudit 0 failing checks after every kill, the fourth launch finished the last
  98 files, and the rows (file, ordinal, kind, key, locator) came out byte-identical to the
  uninterrupted run, no ordinal twice. NEURAL ENGINE MODE, the same clone and a warm ANE cache: the
  first pass finished the 420 text PDFs needing no picture in 37.7 s with the image kind not in; the
  65 that do got their 240 pictures in the pass after it was (470 s from launch); rows identical to
  the GPU run, 0 failing checks, 0.03 s of GPU in all, searches p50 3.8 ms / max 22 ms, no
  main-thread block over 100 ms.
- NOT DONE: a bare page's words (a scan's are read by Vision on the screen-text lane; a bare page
  inside a text PDF is found by its picture only), and the label for a figure page ("Scanned page 2"
  where it was never scanned).
- PDF TABLES, MEASURED AND NOT BUILT. PDFKit reads a page in the order the file draws it: a table
  drawn row by row reads as rows, one drawn column by column as a list of labels and then lists of
  numbers ("Total liabilities" 16 lines from its "48,214"). 400 sampled PDFs: 77 of 311 text pages
  had rows split that way, 12% of those rows read whole. Rebuilding rows from line geometry costs
  ~3% over page.string, but geometry cannot tell a table from prose in columns: 6,894 two-piece rows
  were two-column prose (nearly full), and three-piece rows fill anything from 10% to 100% of their
  span. macOS 26's RecognizeDocumentsRequest can: it found the synthetic table drawn either way and
  nothing in 2-, 3- and 4-column prose (English and Chinese). But it costs 0.86 s a page p50 (the
  same at 1,600, 1,024 or 768 px; 768 missed 6 of 44), run only on pages with 3+ consecutive split
  rows of 3+ pieces (13% of text pages here; it confirmed tables on 44 of 1,355, 3%): ~11 minutes for
  this Mac's PDFs once, and the rebuilt text must be kept for passages and read_file, which cannot
  wait on Vision. Not built; the `ocr` tool already reads a page's tables as HTML for an agent that
  asks, at a few seconds a page.
- CSV AS TABLES, MEASURED AND NOT BUILT. A CSV is plain text, so its pieces past the first have no
  column names. Built and taken out again: a CSV or TSV new to the index read as one sheet (fields
  split outside quotes, each record numbered by the line it starts on) and cut as a sheet is, the
  header atop each piece, located by its cells ("A137:G141"); one the index held kept its line cut,
  edits included (Han: "only for new files? so no reindexing for existing users?"). That part held:
  an 0.19.6 index of 150 of this Mac's CSVs read none again, and an edited one kept 33 of its 34
  chunks. THE COST of a CSV new to the index (fresh indexes of the same 150, 9.3 MB, Nano, isolated
  instances, interleaved):

      cut                      index time     rows      pieces cut (no embed)   characters
      lines (0.19.6)           19.1-19.2 s     4,547    4,541                   9.3M
      table, a full chunk      27.3 s          6,224    6,224                   10.5M
      table, half a chunk      53.5-53.9 s    13,918   13,918                   11.0M
      table, a quarter         67.9-71.0 s    31,078   31,078                   12.7M

  Every table cut repeats the header, so none costs what lines cost, and a wide table's header
  (capped at half a piece) leaves a quarter piece room for one row: a 24-column CSV went from 130
  pieces to 3,579. THE EVAL (Tools/eval/office/orders.csv: 900 orders, three items named once and
  one order number; tag `csv`, 4 queries, each answer at its rows or a line chunk starting up to 90
  lines before; the bed 155), MRR `csv` / `sheet` / ALL, fresh indexes:

      cut                      Nano                     Small
      lines for CSV            0.500 / 1.000 / 0.890    0.625 / 1.000 / 0.923
      table, a quarter         0.800 / 1.000 / 0.898    1.000 / 1.000 / 0.929
      table, a full chunk      0.511 / 0.750 / 0.874    0.500 / 0.800 / 0.904

  The gain is the small piece, and the small piece is the cost; a full chunk costs 43% and finds
  nothing lines do not. Han, on the quarter's cost: "definitely i dont want this". CSV is cut a
  line at a time, as in 0.19.6; the eval keeps its `csv` queries. Sheets keep a quarter of a chunk:
  never indexed before, they slow nothing that was, and at a full chunk they lose their rows.
- READ_FILE ON WINDOWS LINE ENDS (since 0.18.0, found checking the agent surface): it split a text
  file on "\n", and "\r\n" is one Character in Swift, so a CRLF file (Excel's and Python's CSVs
  among them) read as one line and every "Line 36" past the first was "past the end". Lines are now
  split by Character.isNewline, as the index counts them (TextSliceTests; fails on the old split).
- MCP, CLI AND HTTP (2026-10-28, an isolated instance over the bed's decks, workbooks and figure
  PDFs): a slide hit served as the document at "Slide 4" (a hit on its picture shows the picture's
  tags as its passage, as an image hit does, even on a slide with words), a sheet's at its cells ("Stock A508:D518"), a figure page at "Page 2" (kind
  scan, an inline page image as a scan's); `ext` takes pptx, xlsx and numbers; `kinds: text` holds
  the slide pictures (text implies scan); read_file reads a slide, a sheet from a row under its
  header, and (with the fix above) a CRLF file at any line; file_status counts the new chunks.

## The served surfaces reviewed by an agent (2026-10-29)

Another agent drove MCP, the `omni` CLI and REST against 0.19.6 and read the router and adapters.
Every finding below was reproduced on an isolated 0.19.6 instance over a generated corpus (15
"Invoice (N)" files, notes, a pair of copies), then checked on the fixed build over the same corpus.

- CONTENT_KEY WAS THE DIGEST READ AS C TEXT. `dedup.key` is the 16-byte digest (a BLOB since v5);
  `contentKeys` read it with `sqlite3_column_text` + `String(cString:)`: mojibake, cut at the first
  zero byte (the agent counted 31,829 of 541,569 keys with a zero, 2,053 starting with one, so
  `""`), and 110 (key, size) buckets of different files that agreed. ResultGrouping's exact tier
  compares the same string, so files of one size whose keys cut short alike stacked as "exact"
  copies. Now hex, as `contentDigests` already read it. 0.19.6: 0/8 rows 32 hex; fixed: 8/8.
- A DENSE HIT HAD NO SIZE SINCE SCHEMA V4. The snippet fill set `size` from the chunk row; v4
  (67505fe, 2026-08-11) narrowed the row and dropped it. A hit found by meaning carried 0: REST and
  MCP rows had no `bytes` (0/8; the name matches had it), the results list's Size column was empty,
  and grouping's size guards passed everything (0 is "unknown", comparable to any size). Every
  dense constructor now takes the resident file size, as browse already did. ServedRowFieldsTests,
  failing on the old code (10/10 hits size 0, every key not hex).
- REST PAGES REPEATED ROWS. `/v1/search` cut its pool at top_k + offset; `fuseLexical` takes
  min(topK, 24) name matches, so a small top_k admitted fewer of the tied "Invoice (N)" names and
  the order moved from page to page: five pages of 3 had 1 repeat (grouped) and 7 (flat), and
  neither equalled one call of 15. MCP never cut below 30 (fetch >= 90, so always 24 names). REST
  now uses the tool's floor: pages equal one call, 0 repeats, and REST and MCP give the same order.
- REST IGNORED TOP-LEVEL FILTERS: `{"query": ..., "ext": "md"}` returned .txt too, and any unknown
  field was taken silently. The filters are now read flat (as the MCP tool takes them) or from
  `filters`, not both, and an unknown field is a 400 naming what the endpoint takes. The response
  adds `offset` and `ranked`, as `omni search --json` has.
- Smaller, each reproduced: GET on a POST route is a 405 with `Allow: POST` (was 404); the 413 body
  is the error envelope (was a bare string); `/v1/embeddings` names the model that embedded (it
  echoed any `model`, "nope" included); `/v1/files/status`, `/v1/files/tags`, `file_status` and
  `tag_image` refuse a relative path (read as rooted, "docs/CLI.md" came back not indexed);
  `omni read_file` prints its header to stderr (`> x.md` is the text alone; MCP clients still get
  one block); `omni pause_source <key> --paused false` takes `false` as the flag's value (it was
  joined into the key); `omni add_source <path>` takes the bare path (`_meta`
  io.hanxiao.omni/bare); `tag_image`'s hint names `recompute`, not `recompute=true`; a queued file's
  `file_status` says "behind changes waiting since", the queue's time, not the file's.
- Not changed: `structuredContent` only for the CLI is the earlier measured decision ("The index
  that paused itself"); `/v1/embeddings` still takes any `model`, since OpenAI clients send their own.

## A removal cut short by a quit (review 2026-11-02)

Removing a folder (or a Photos source) changed the user's list at once and deleted its rows after,
in a detached task or, with a pass running, from `pendingRootRemovals` once the pass had stopped;
both lived only in memory, and a quit `_exit`s without waiting. A quit, a crash or an update's
relaunch in between left the rest of the folder in the index, and nothing ever removed it: the
launch pass reconciles only under the roots it crawls, by design (a settings reset must never purge
an index). Reproduced on 0.19.8's tree: a 40,003-file folder removed and Quit 0.2 s later, 24,039
rows left, and after the relaunch the sidebar listed only the other folder while a search returned
91 of the removed one's files (`Big` in the Folder column). The 2.35M-file folder takes 478 s, so
the window is minutes on a real index; a model reload cleared the pending set the same way.

The removal is now owed in the index (`VectorStore.owedRemovals`, meta `owed_removals`, one queue
hold per read-modify-write) from the moment it is asked until `dropRemovedFolder` has deleted the
rows. The open after the launch-ready point finishes what is owed (`finishOwedRemovals`), through
the same drop, unless the key lies inside a source again (added back before its delete ran), which
keeps its rows. Measured on the same folder: removed and Quit 0.2 s later (23,875 rows left), the
relaunch logged `owed removals at open: 1 to finish`, the search returned only the kept folder and
the key was gone; removed, Quit, and relaunched with the folder added back: `0 to finish, 1 added
back`, 24,453 rows kept as unchanged and only the 15,550 already deleted embedded again.

NOT DONE: an index whose preferences were reset (the reviewer's case: its test copies keep
preferences outside the index, and a launch without the folder list showed rows with no source).
The index does not record its sources, so nothing can prove which folders they were; reading roots
back from the rows' paths would be a guess.

## A full test's findings in the store and the served surfaces (2026-11-03)

- `in:` BY A FOLDER'S OWN NAME. The results' Folder column shows a folder by its name, and `in:Edge`
  typed from it was read as the path "/Edge": no results and no word why (the box's own chip read
  `in:Inbox` while browsing, which typed by hand did the same). A value that is neither a path nor
  a root's name is now a name (`SearchFilter.folderNames` / `excludeFolderNames`), resolved at
  search entry with the tag terms to every indexed folder whose path ends in its components, any
  case (`PathTable.folders(named:)`, one pass over the resident directories, cached with the tag
  sets); a name no folder has matches nothing. FullTestFixesTests pins both reducers.
- A BINARY WITH A TEXT EXTENSION IS NOT TEXT: 200 KB of random bytes named .txt became 103 chunks of
  Latin-1 noise. A NUL in the first 8,000 bytes (git's and grep's test; no encoding Omni reads puts
  one in text) leaves it unread, whole or streamed; a UTF-16 or UTF-32 byte-order mark is text. A
  PDF that needs a password is not indexed: its pages came out blank and it was a one-page "scan".
  `file_status` says which of these a file is, and empty and unreadable apart. An index that already
  holds such a file keeps its rows until the file changes: they are noise, not damage, and finding
  them would mean reading every text file again.
- A PDF PASSAGE CARRIES THE PAGE IT STARTS ON. A chunk's locator is the page holding most of it, so
  the sentence that matched at the foot of page 238 was shown, served and opened as "Page 239", and
  an agent reading page 239 did not find it. `PassageRecovery.passages` locates each PDF window by
  its opening words on the pages near its chunk's (`PagePhrase.page`), kept by chunk and window, four
  documents open at most; the rows, the passages panel (which now shows each chunk's window, not its
  stored opening), PDF page pick, `search`, REST and `search_inline` all take it.
- `omni` RESOLVES RELATIVE PATHS in the shell's folder: it sends its working directory in `_meta`
  and the server resolves the path arguments of a CLI call against it (`read_file notes.txt` had
  answered "/notes.txt is not in Omni's index"). Other clients are untouched.
- `VectorStore.copies(ofContentKeys:filter:)`: every copy of a content key the filter allows, one
  indexed read (`idx_dedup_key`), for a stack to hold its copies outside the result pool; and
  `SearchFilter.recentsPaths`, a Recents scope taken when a search started, kept by its refreshes
  while files index (ui.md, "A full test of the release candidate").
- INDEX TIME: 6,797 files in 74.8 s against 74.5-75.1 before (the NUL test reads 8 KB of a long
  text file before it streams; short ones are tested where they are read).

## The implicit state machines (2026-11-06)

An audit of every lifecycle held in flags, optionals, tokens and ordering found 177 of them. 23 were
wrong in a way that matters; all 23 are fixed. What is worth keeping:

- A CANCEL CLEARED WHILE A PASS WINDS DOWN DELETED THE INDEX. `drainPendingFSChanges` reset the cancel
  with no check that a pass was still out: an OCR run ending or the Neural Engine stand-down lifting
  reaches it then. The pass's walk had already stopped, so an empty queue read as a finished walk and
  the sweep removed everything it had not reached. REPRODUCED in the app (0.19.9, isolated, 30,001
  indexed files, 300 images at the front of the walk so the consumer is inside a GPU call, one
  `stall:queue` then `ocrrun:on;wait:0.2;ocrrun:off`): 30,001 -> 751 files. This build: 30,301. Three
  changes: the drain refuses while a pass owns the indexer, the walk reports that it stopped
  (`WalkOutcome.stopped`, read by `takeWave`), and a pass that ends abandons its walkers.
- WHAT THE SWEEP MAY CONCLUDE (SweepProofTests). A folder that cannot be opened or listed in full is
  `WalkOutcome.unreadableDirs`, and its rows stay; the blind-root guard covered only a root with no
  files at all. `seen` is recorded when a file is taken from the walk, not when its turn finishes: a
  changed file whose read stalled was deleted. An existence check would have been wrong: a file a
  nested ignore rule now excludes exists, and the sweep is what removes it.
- EMPTY MEANS TWO THINGS. On the watcher path `[]` deleted a file whether it had no content or the
  tower had failed, and one failed image batch deleted all 16. Only a payload that decoded to nothing
  deletes now (`DecodedItem.holdsContent`). The full pass never deleted on empty.
- A LATER TURN THAT FAILS KEEPS ITS CURSOR. The cursor is all that marks partial rows unfinished.
- THE SESSION THAT PUBLISHES THE SPLIT HAS TWO MODELS. Resident rows are still v4, each on its own
  position; `chunk.slot` names the lowest. Deleting the file on the lowest released a position a
  surviving content still named: a hole on a live content, then, once the free list handed it out, the
  old content scoring as the new one after a reopen. `repointSurvivorsOfReleasedLocked` moves the
  survivor to a position a live row of its own reads, staged if that is past the claim. THIS IS A
  ROUTE TO THE OPEN RACE in "the write-path race that records a hole" above; whether it is the only
  one is not proven. `retireContentsSharingAPositionOnceLocked` sends any two contents already on one
  position back to their files, once per index: 0.69 s on 6,213,798 contents, none on the bench index.
- A KILL BETWEEN THE TWO TRANSACTIONS OF A WRITE left `chunk.slot = -1` for good, and the v4 drop's
  proof refused on every attempt, though the comment said the next stamp would write it back. The
  by-slot load writes back what it places, one position per content. On v4 the backfill reopens.
- A RECLAIM'S RESUME ranks the column its plan read (`vecs_compact_column`, written with the marker): the
  tables cannot say while both exist. A resume that cannot finish leaves the marker and the open answers
  `storeUnavailable`, which the app waits out.
- `beginTxnLocked` REPORTS FAILURE. Past `busy_timeout` under a split build or v4 drop, every later
  statement ran in autocommit and failed in silence while memory dropped the rows: they came back at
  the next open. First transactions now do nothing and are retried off the queue (`retryWhileLocked`,
  `storeBusy`); a placement transaction carries on in memory with the slots unrecorded, which the
  next open records, and statements fail at once rather than waiting per statement on the queue.
- THE BACKFILL FLAG IS ASKED AGAIN AFTER THE v3 CONVERSION, which is what creates the column it asks about.
- GENERATE TAGS IN A PAUSED FOLDER cancelled every later pass, for good: the request outlived the pruned
  path. REPRODUCED: 16,443 cancelled passes in the 34 s after the folder was resumed. This build: 3
  passes in the whole run, none cancelled.
- VISUALIZE WITH THE FOLDER ROW SELECTED wiped itself (shipped in 0.19.9): the row taken off because
  the scope moved went through the handler that clears the map. REPRODUCED: no `map fit` line in 0.19.9;
  this build logs `map fit=1876ms` and keeps the folder.
- "PORT IN USE" SURVIVED A NEW PORT. REPRODUCED: 0.19.9 never listens on the new port; this build does,
  and switching off clears the failure.
- The rest: a failed Neural Engine build deferred images, audio and video for good; a cancel in the
  pass's prelude was erased by `index()` (`cancelClearedByCaller`); a malformed `pair.begin` held the
  pairing slot; `.unlinked` outlived a new pairing; moving the index left `link/` behind
  (`IndexRelocation.companionFolders`); a model switch waited 60 s and then started beside a run
  still out; an engine reload installed a superseded model; the OCR model screen had no way out; a
  cache answer dropped on leaving OCR mode stranded its pages; the folder browser's stale check
  compared a value with itself; Cancel on a remote file only hid the label.

NOT RUN: the OCR, engine reload, model switch, folder browser and remote Cancel fixes have no unit test
(the app target has none) and windows too narrow to hit from a script: built and read, not reproduced.
`Scripts/migration-chaos.sh` was not run, because it does `pkill -x Omni`.

MEASURED, 0.19.10 against this build, on fresh clones of the 9.7M-row bench index, interleaved. Search
digests identical (134b9ff183fd2f29, a5d92396d17c86a6, 45701c093aaaafe4, ca10cc003e695e91), on v4 and
after the migration. Search p50 on a migrated clone 4.4 ms. `mutbench --crud delpaths 4000 64`: op 10.65 s
against 10.42 s, search p50 74.0, 51.1 against 36.0, 40.0 ms. `update 2000 64`: search p50 72.1, 71.8
against 72.7, 69.9 ms. Crawl of 43,179 files: 0.59, 0.41 s against 0.44, 0.40 s. Later opens 3.4 s in
both. First open of a migrated index: 33.5, 35.0 s against 35.1, 38.1 s, of which the one-time check is
0.69 s; the rest is not separated from noise at n=2. KILLED at 30, 120 and 240 s of the migration: 0 failing
checks and the same digest each time; the 30 and 120 s kills landed before the split committed, the 240 s
one after the migration had finished, so no kill landed between the publish and the drop.

## The state machines, run (2026-11-07)

The second audit's catalogue (`docs/review-2026-11-06/implicit-state-machines.md`), every confirmed
problem reproduced before it was fixed, each fix with a test that failed on the unfixed code and a
negative control that fails with the fix taken out. The store's are here; the indexer's, app model's,
views' and served surfaces' are in their reviews' status tables (same worktree convention, kept with
the catalogue).

- A NEW CONTENT TOOK THE POSITION A SURVIVING CONTENT STILL NAMED, on any index, no kill. One batch,
  a passage moved between files, the receiving file first: the source's position was released in T1
  and handed out again in T2 of the same write, and the moved passage then read the newcomer's bytes.
  REPRODUCED: score 0.168 instead of 1.0, still wrong after a reopen. `seatKeptContentsLocked` claims
  every kept content's position before anything is placed; the allocator's free set is now the truth
  and the heap only orders it (a claim of a position never free used to block its later release for
  good). The shared-position check runs once more on every index (`_2`). Seeded churn, 8 seeds x 120
  rounds: 0 positions shared; with the seat removed, 254 failures.
- THE SPLIT'S BUILD HOLDS THE WRITE GATE from before its first read until its publish. Four states
  went with that one rule. A write waiting on the SQLite lock held the store queue 5 s an attempt for
  as long as the build ran (a search waited over 1 s; now under 1 s with a write waiting). A delete
  that got in between the commit and the publish left an occurrence of a file that was gone, and the
  next open refused the index (the app then rebuilt it); a rewrite there kept its old content and key
  for good, and a shorter one kept ghost occurrences. A row committed between the first read and the
  lock failed the first invariant after the whole transaction. A build that took the lock between a
  write's two transactions left that row unplaced. The catch-up pass is deleted: nothing can arrive
  for it to catch up with. AN UNPUBLISHED BUILD IS BUILT AGAIN, not adopted: a rewrite of the same
  length keeps every count its invariants check, and adoption kept that file on its old key.
- ONE MAINTENANCE OWNER (`maintenanceOwner`) for the build, the v4 drop and the reclaim. A reclaim
  that committed before the build's lock renumbered positions the build had already read, and the
  build wrote them into `chunk.slot` past its invariants.
- A RELOAD THAT FAILED IN SESSION left an empty, writable store over a full vector file, and the next
  write mapped a fresh file over it: one page, every vector gone. `beginTxnLocked` now answers busy
  while the store cannot load, and the reload tries again (30 s, doubling).
- THE RECLAIM MARKER GOES BEFORE THE COPY, and the copy only if the marker went: copy gone with the
  marker standing reads as "the rename happened", and every content was renumbered over the file the
  rename never touched (REPRODUCED with one held lock at the open). A resume that fails for a reason no
  wait cures is a store error, which reaches the rebuild; it read as busy, retried every 30 s for ever.
- THE PUBLISH SESSION'S TWO MODELS, twice more: its whole-file reclaim ranked `chunks.slot`, which a
  content written since does not have (now declined until the next open), and its compaction wrote
  positions to `chunks` (now through the occurrences, to `chunk`).
- TWIN FILE ROWS EXIST ON A REAL INDEX: the bench index, copied from Han's, has one group of two. Memory
  holds them as one file and SQL deleted one spelling, so each rewrite released a position a live
  content kept. Merged once per index at open: the older row goes, the newer is marked changed. A file
  row gone with its occurrences left behind is repaired at the refusal instead of rebuilding.
- Smaller: a wipe took the reuse debts' table with it but not the debts; the two "split done" flags
  are one statement; a persist already writing put back a quant replica a drop had removed (an epoch
  now); the slot backfill runs from the caught-up stamp; a killed reclaim's copy is deleted at open;
  an earlier stamp deadline replaces a later one (a five-minute reclaim wait swallowed the rest); an
  interrupted vacuum stays owed; a passage whose file was away for a moment is asked again; a key
  retired twice failed UNIQUE and rolled back every open (the id now follows the four 0xFF bytes); a
  lock that outlasts the 210 s wait is reported to the caller (`wipeChunks`, `deletePaths`,
  `deleteUnderFolder` return false), and the app does not settle a folder's removal on it.

NOT REPRODUCED: a second kill during a reopened backfill (a test now covers it, and passes on the unfixed
code). RESIDUAL: a content that already shared a position with another before this build, whose other
sharer has since gone, holds bytes nothing can check.

A COMPARISON THAT WARMS ONE ARM. `mutbench --crud rename` read 25% slower SQL on this build, on a clone the
fixed build had migrated, in every order. Bisected to the store, then to nothing in it: the baseline
build did not know the renamed `_2` key, so its open ran the once-per-index shared-position check, a
full read of `chunk`, and the timed op then found those pages warm. With the old key also set on the
clone, both read 2.53-2.60 s of SQL. An A/B over a once-per-index step has to mark it done for both arms.

The second round, after the first was called done:
- THE RANGES THE AUDIT HAD NOT READ held four more. A row past the quantized base that reads one of its
  positions (a copy that shares a folded content, a vector the free list put in a hole) adds no
  position, so nothing folds it in, and every per-position fact was still its old owner's: a search
  scoped to a copy's folder never saw the copy (REPRODUCED: `/b/copy.png` absent from `in:/b`), and a
  date filter read a re-indexed file's old time when its vector went back into a base hole
  (REPRODUCED). Those positions are candidates by right now (`reusedBasePositionsLocked`), judged per
  row, whenever a mask or a lift was applied by position; a plain search reaches them by score (the
  score and the dead mask are right there). Patching changed dates into the GPU table was tried
  first and changed no answer once the positions were taken: reverted. The 1-bit tier's signs were never cleared, and a model switch in session multiplied
  [rows, 1024] by 768 signs (fatalError); they are rebuilt at a new width. The folder counts handed back
  a walk an older request's interrupt had cut short as the answer (REPRODUCED with an interrupt on the
  first row); it starts over. The lift cache now resets with the slot mirror a tail reclaim moves
  (REPRODUCED: stale after three slices).
- THE FOLDER MAP'S FIRST HOLD grew with the folder: 353 ms for the root of the bench index, most of it a
  path String per file built on the store queue. The streamed pull walks in slices of 2M rows (a write
  between slices starts it over), builds the names off the queue, and pools the landmarks in a hold of
  their own (55 ms for 15,000).
- A RELOAD'S HOLD waited for a label cache build when the cache was missing: indexing held 1.9 s,
  0.4 s with the cache built before the hold.
- NEURAL ENGINE BATCHES BESIDE QUERIES wait as 0.19.11's did, with two ways out. 0.19.11's batch waited
  for the query count to reach zero, so two clients searching back to back starved it, and a Pause
  waited with it until they stopped (Nano 65.7 s, Small 71.0 s after the Pause). Round one gave the
  batch a fifth of the Neural Engine and one sequence a call: the batch finished, but every query
  paid (Nano p99 18 -> 113 ms at two clients, 137 -> 232 at sixteen) and a batch beside one client
  took 27% longer. Now a batch goes when no query waits (as before), once it has waited 200 of its
  own last call's lengths (about 0.5% of the Neural Engine), or when indexing stops
  (`Embedder.indexingStopping`, from `Indexer.cancel`), after which it goes one call at a time with
  the waiting queries let in between. Counted from the last call instead of the wait, the first wait
  of a burst went at once and moved Small's 10 s burst p99 38 -> 46 ms; with a 5 s floor before any
  call was timed, a fresh process's first nonstop minute answered 1% fewer queries (60 s now). Run
  flat out after a stop, the batch finished 6.9 s (Nano) / 13.7 s (Small) after a Pause, but NSLock's
  unfairness held queries behind call after call (Small p99 up to 825 ms); one call at a time it
  finishes 13.4 / 26.8 s after, and a query waits one call (Nano 220, Small 455 ms p99), what a
  single client waits beside indexing in 0.19.11 (186 / 360 ms). Against 0.19.11, interleaved: query
  p99 with 1, 2, 4 and 16 clients and in 10 s bursts the same, the burst's batch done when it was,
  and a Pause beside four clients done in 13-27 s where it waited until the searches stopped (66-71 s).
- `testFrozenPeerGoesOffline` failed in 2 of 4 full runs, never alone. A's hello reached B through the
  test's proxy with A's own port, B dialled A straight back (as 0.19.11 does), and when that direct link
  was the one kept, swallowing the proxy's bytes changed nothing: 1 to 5 misses in 25 under load, with
  pings and pongs flowing after the "freeze". The test now waits for the proxy to carry the pings
  before it goes quiet: 0 misses in 50.
- Served and linked search refuse while the index waits to be rebuilt for a new model (old vectors,
  new query), and the Link sheet says when Local Network access is off instead of spinning.
- AGAINST 0.19.11, round two (bench index clones, each arm settled by its own build; load average ~11
  from other work throughout): the four search digests identical (134b9ff1, a5d92396, 45701c09,
  ca10cc00), 0 failing checks; `update` 21.3 -> 20.6 s with search p99 305-939 -> 328-496 ms, `delpaths`
  18.5 s in both with p99 226-259 -> 234-266 ms (four interleaved rounds); retrieval eval (Small)
  identical on all 175 summary figures; served probe 0 rank changes of 125, load equal (about 140/s with
  one client, 315/s with eight and 32, 0 errors) with a lower p99.
- THE EVAL THAT WAS NOT THE SAME EVAL. Round one's baseline read ALL MRR 0.888 against 0.923, `deck-pic` and
  `numbers` 0: its tree had no `omni-pages` in .build/release, so decks and Numbers documents were indexed
  without the helper that draws them, and nothing said so. Built there, the baseline reads 0.923. A
  baseline tree needs every helper the measured path launches, not only the tools named on the command.
- THE MAP'S HOVER, RUN. A refit with the same file count (a file swapped in the shown folder) bumps the
  generation while the old points are still drawn; a hover then resolved a dot of the old layout to the
  new projection's row. No event reaches SwiftUI's hover without the real pointer (NSEvent posted, and
  a CGEvent posted to the pid: 0 hovers either way), so the handler itself was run, for a grid of
  points posted to it in the app, with the new points held back 15 s by a temporary launch argument
  (removed). 40 notes, one swapped: in the held window, without the generation check, 48 of 130 hovers
  on a dot named another file (pointer on note-35's dot, chip "note-32"); with it, none resolved; on
  the first map both named every dot right.
- THE 1-BIT TIER COULD NOT SEE A PATCHED POSITION (found by running, not by the audit; in every version
  through 0.19.11). `patchScoresLocked` writes a rewritten position's exact cosine into the coarse
  scores, the affine and full tiers' scale; the 1-bit scan scores the rotated query against a row's
  signs, about sqrt(dim) larger, so a vector the free list put in a hole scored ~1 among codes scoring
  ~10 and never reached the candidates until a fold re-packed it. On a bench index clone (`omni-verify
  basereusecheck`: 40 real files re-indexed with new vectors, each searched for): 0.19.11 found 32
  plain, 37 in their own folder; the 8 missed were the ones a fold during the write had not reached
  (stored vectors exact, cosine 1.0000, all 8 in `patchedSlots`). Patched positions on that tier are
  scored now from sign codes packed on the spot, the way the fold packs them (`patchBitScoresLocked`).
  At most 16 positions are carried before a rebuild (`patchedRebuildThreshold`). Its cost, apart from
  the hole reclaim (`OMNI_HOLE_RECLAIM=0` in every arm, 0 relocation slices in every run; with the reclaim
  running, the slices swamp it), `update 2000` on the bench clone, the old patch and this one switched in
  ONE binary, three interleaved rounds: 1-bit step p50 1.2 / 1.2 ms, p90 156.5 / 152.1, p99 189.0 / 178.0;
  whole search p99 per run 250-339 / 251-269 ms (0.19.11's own binary 280-330). A variant that built the
  query's planes once for both scans and left the packing lazy (two fewer GPU waits a patched search)
  measured no better on the step (p50 1.2, p90 155.6) and worse on whole-search p99 (334-377, in the
  host gather it does not touch): not taken. One earlier reclaim-free round read the fix's updates
  0.7-1.8 s slower; op time within one arm spans 18.9-28.0 s on this machine, and the paired step is
  equal.
- AGAINST 0.19.11 ON XCODE 27.2 (26.6 was removed from the Mac mid-run; both arms built with `swift
  build --build-system native`, kernels from the last 26.6 app build): Neural Engine probe equal on every
  cell in two interleaved rounds per arm, except the stop cell (finished 65.9 s after the stop -> 13.1-13.4
  s); retrieval eval identical on all 175 summary figures; parity cosine 0.99994, tokens all match; full
  suite 1,047 tests, 0 failures, 1,482 s (1,452 s on 26.6; the 747 tests timed in both runs 1,021 ->
  1,045 s).
- THE RECLAIM THAT STARTED AT LAUNCH (in 0.19.11 too; found by running, not by the audit). The hole
  reclaim waits for 30 s without writes and 60 s without a search, "an app nobody is using", and both
  clocks started at `distantPast`: an index nothing had written to or searched since it opened read as
  idle for ever, so the first coverage stamp after an open started a reclaim whenever it came before the
  first write and the first search, beside the catch-up and the user's first queries. The tombstone
  collection had the same clocks. On a settled bench clone the race went both ways for the same build:
  `delpaths 4000` took 17-24 s with 0 relocation slices, 70-114 s with 400-770 slices, 226-346 s when the
  reclaim ran on (1-2.2M moves), search p99 ~270 -> ~650-730 ms. This morning's 26.6 rounds drew none and
  this afternoon's 27.2 rounds drew it, which first read as a toolchain slowdown; with both arms drawing
  it the slice costs are equal (memory step 3.9 ms a slice in both). Both clocks now start at the open
  (`openedAt`). Run: three interleaved rounds, 0.19.11 drew it in 2 (603 and 773 slices, 100 and 114 s),
  the fix in none (18.5-24.0 s); an open left alone still reclaims, 0.19.11 at 48.8 s after launch, the
  fix at 63.3 s (60 s after the open); `testAFreshOpenIsNotIdle` fails on the old clocks (2 audits right
  after the open). Before comparing `mutbench` runs, count `[relocate` lines.
- THE MAP'S HOVER WITH A REAL POINTER (computer use, Han's approval, 2026-11-07). A scratch copy of the tree
  held a refit's points 30 s and could switch the generation check off; same 40 notes, same layout in
  both launches. Before the refit both named every dot read (note-33, note-19, note-17, note-14, note-2).
  In the held window, check off: 3 of 5 dots named another file (note-19's dot "note-10", note-14's
  "note-1", note-2's "note-38"); check on: no chip and no ring on any dot tried. After the new points
  landed, hover named the new layout's dots (the added note an outlier). The shipped app's hover is the
  same code without the hold.
- XCODE 27.2 FOR THE APP (Metal Toolchain 27B47 downloaded with Han's approval, 839 MB). Both apps build
  (`build-app.sh Release`, ~5 min). Its Metal compiler gives different kernels (3,836,652 bytes against
  26.6's 3,817,916); with them the four search digests are 0.19.11's in both arms, store audits clean.
  OCR: 40-page digest a35ef0f9c8fe8ad single and f1ed744e12ae453 at width 32 (a 9058f337 variant once,
  beside another process at 25% of the GPU: admission paces by elapsed time); hard2 page for page the
  same as the 26.6 build of the same OCR code (greedy 8/10 exact, CER 0.0086, misses at the same
  characters; width 10 7/10, 0.0087); `--probe-qmm` shows the known MLX 0.31.3 M=2/3 bug untransposed
  only. In the app, interleaved with the 26.6 app: 44.7 / 45.3 s against 45.0 / 45.2 s for the long scan,
  first page 12.3 s in both.

## A file's facts (2026-11-12, found by killing the 0.20.3 update)

A file has rows of several kinds: a screenshot is a picture row with its size and text rows with
none, a video its frames and then a soundtrack, a PDF text and then scans. Two things the store
keeps once per file were taken from whichever row came last.

- ITS SIZE AND DURATION. The database's `files` row is written from the file's FIRST chunk. In
  memory `fileMeta[fid]` was written by every row, so the last won: a screenshot's text rows (0 x 0)
  zeroed its size, the row file (`index.sqlite.rows`) was stamped from memory with the zeros, and an
  open that rebuilt from the database gave the size back. One file answered a search with or
  without `width`/`height` by how its index had last been opened. Found when a SIGKILL 3 s into the
  screen-text backlog and a reopen answered with dimensions where the unkilled run had none; the
  killed one was right.
  First row wins now (`setFileMetaLocked`: only while the file has no live row counted; replace()
  drops a file's rows before it appends, so the first row written is the newest). The row file
  carries `firstRowFacts`; one without the key was written under the old rule, so adoption reads the
  five facts of every file from `files` (`fileFactsToCorrectLocked`: one ordered walk, rejected as
  "file facts" if the database and the row file disagree on which files exist; a `files` row with no
  chunk is passed over), applies what differs and asks for the row file once more
  (`lastStampedGen = -1`). Killed before that write, the next open corrects again and answers the
  same (FileFactsTests).
- ITS KIND. A file is counted (the filter menu, `knownFiles`) under its first row's kind. The count
  was taken away under the LAST REMOVED row's kind: every deleted screenshot left "image" one too
  many and "text" one too few until the next launch, and `knownFiles` named a screenshot "text", so
  a pass with Images switched off and their rows kept read it as a text file the walk had not found
  and removed it. `countedKind` keeps the kind each file was counted under (FileKindTests).
- THE TESTS HAD NOT BEEN OPENING A ROW FILE. A row file is written only when the vectors are in
  their own file (a store written once is not: `row-stamp SKIPPED: persistent false`) and adopted
  only at a vector width the scan's quantizer takes (64; at 8 the header is rejected). FileKindTests'
  "opened from the row file" had been an open from the database. Both classes now use 64-wide
  vectors, write a file a second time, and assert `adoptedRowSidecar`.
- THROUGH THE APP, on clones of a settled index 0.20.2 wrote (321 files, 82 of them shots): the
  first open by this build logs `store file facts from the database: corrected=78 files=321 ms=0`,
  the second open logs nothing, and launch is ready in 801-830 ms either way (0.20.2: 818-826 ms).
- COST, on the 9,729,693-row, 2,677,260-file bench clone, 0.20.2's tools against this tree's,
  interleaved, release: adoption of the older row file 1,670 / 1,705 / 1,668 ms before and 2,139 /
  2,113 / 2,075 ms with the one-time read of `files` (444 / 450 / 437 ms of it; corrected=0, no
  file there has a later row with other facts); a row file written by this tree 1,959 / 1,980 ms
  against 0.20.2's 1,982 / 2,081 ms on the same settled clone. The four search digests are 0.20.2's
  in every open (134b9ff183fd2f29, a5d92396d17c86a6, 45701c093aaaafe4, ca10cc003e695e91), p50 4.1-4.2
  ms in both. `mutbench --crud` on fresh clones of the settled index, 0 relocation slices in every
  run, audits clean:

  | op | 0.20.2 | this tree |
  |---|---|---|
  | update 5,000 files | 25.30 s (42.40 s the first run of the session, a cold cache) | 25.21, 25.40 s |
  | update, search p50 / p99 | 11.8 / 365 ms | 13.2 / 369, 13.5 / 343 ms |
  | delpaths 100,000 files | 87.80, 90.79 s | 86.27, 87.17 s |
  | delpaths, search p50 / p99 | 9.0 / 322, 9.9 / 315 ms | 8.8 / 345, 9.5 / 309 ms |

## The buffers one image left, and the dates a served answer spelled (2026-11-30)

- THE IDLE TRIM IS 5 S, NOT 60 (OmniEngine, "FIVE SECONDS, NOT SIXTY"). MLX's buffer cache was let
  go after sixty idle seconds, which never came with Screenshots on (an indexed shot is an image
  through the engine every 16 s or so of use): 542 MB held all day. Measured with the two delays
  back to back and a query on the 9.73M-row bench index with the cache let go before each
  (`OMNI_SEARCHREAL_COLD=1 omni-verify searchreal`: 17.2 ms p50 against 16.9, digest
  134b9ff183fd2f29 as before); the table is in docs/screenshots.md, "Out of the video faster".
- A SERVED DATE IS SPELLED BY HAND (`ServedClock`): every result row made a DateFormatter (39 µs)
  and every screenshot row five ISO8601DateFormatters (185 µs each). Same text, by test against
  both formatters on ten time zones.
- A SERVED ANSWER'S PICTURES ARE MADE FOUR AT A TIME (`MCPAdapter.fourAtATime`), the first ten media
  results ahead of the rows: 20 searches with ten 3840 x 2160 shots each, 21.2-23.0 s to 5.5-5.8 s.

## A sheet of the pictures (2026-11-30, 0.20.8)

Han: an agent that searches pictures mostly is not looking for one it knows; it does not know what
is there. Could the answer be one picture of them all, "a Pinterest like clipped waterfall", each
numbered, with its name and meta? And then: for agents only, "mcp/cli/http ... not for our human
ui", and "auto clip out all the padding and wide space to make each image look more content rich".

What an image-only answer said before: a path and five tags a result. For the eval bed's penguin,
"pigeon, whale, puppy, snork, elk". `include_images` added up to ten separate 800-pixel JPEGs, ten
images in the agent's context for the first ten results and nothing for the rest.

NOW (`ContactSheet` in OmniKit, `MCPAdapter.sheets`): when an answer's page holds two or more
image or scan results and pictures are wanted, they come as ONE sheet after the rows. Tiles in
columns, each under the leftmost of the short columns (so the numbers run along and down). Over
each tile, from its top left corner, its label: the result's number on a dark plate (the number
its row has); a name (a file's, a screenshot's window); what the name gives way to (a scan's
"Page 3"; a screenshot's time of day, sixteen shots of one window having one name); and what it
is while there is room (a date, a size). Over the picture and not on it: a number set on a corner
hides what is there, and a picture cut to its content begins at its corner. 1,568 wide and no
taller, in as few columns as fit, so the tiles are as large as the count allows (five columns at
most since 2026-12-03, and a page they cannot hold goes on several sheets: the next section;
eight columns and one sheet in 0.20.8). One picture alone still comes as itself.

- FOR AN AGENT, NEVER FOR THE WINDOW. The sheet is made by the served adapters and by nothing
  else (`grep ContactSheet App`: MCPAdapter, SchemaAdapters); the app's results are tiles a person
  scrolls.
  - MCP and the command line: `include_images: true` gives the pictures among the results, mixed
    or not (numbered 1, 2, 3, 6, 8... as their rows are). Not given: by itself when half the
    results of the page or more are pictures (EVERY one in 0.20.8: the next section). `false`:
    never. On the command line a sheet is a saved file under the rows (`picture: <path>`).
  - REST `/v1/search`: `"include_images": true` adds `sheets` to the answer, an array (each
    `mime_type`, `data` as base64, `width`, `height`, `results`: the places of the results on it;
    one object, `sheet`, in 0.20.8). ONLY WHEN ASKED:
    this answer is JSON a program reads, or that an agent's `curl` prints into its own context,
    and a megabyte of base64 nobody asked for is a picture to neither. `ContactSheet.plan` is the
    one rule for which results go on it (ContactSheetTests).
- EACH PICTURE CUT TO WHAT IT SHOWS (`ContactSheet.content(of:)`, then `part` for the tile's
  shape). A tile is small; what is blank in the picture is the first thing it can do without. A
  page with three lines at its top is a strip of those lines, not a white page with a grey smear
  (twenty PDF pages: 4 columns of 382-pixel tiles where the whole pages took 6 of 252, and the
  words 1.8 times the size); a window on a desktop is what is in the window; a full screen whose
  right half is empty loses that half. Read at 384 pixels on the long edge, a row or a column
  goes from an edge while it is
  1. THE MARGIN SO FAR, sample for sample (the picture's first line starts it; a backdrop that
     shades slowly is followed);
  2. the margin CROSSED BY SOMETHING THIN (2% of the side: one line of text), and only when
     margin alone follows the run of such lines (3% of the side) and the side has not lost 2% of
     the picture's changes that way: the clock over the empty half of a screen, a page's number
     under an empty page. When content follows, the run was that content's own edge, and stays;
  3. ANOTHER SURFACE altogether (90% of it differs): a window's edge after the desktop, whose own
     empty page is the margin from there on. Four to a side; a side that keeps crossing them is
     stripes, and the picture is taken again with this rule off for that side.
  Rows, then columns, and again until nothing goes. A twenty-fifth of the picture is kept round
  what is found; content small both ways (a word on a page) keeps a fifth of the page round it.
  The tile takes the content's shape, between a third of its width and one and a half times it
  (`part` widens or deepens the content with what lies round it rather than cut it for the shape).
  Each picture is made once, at about twice its tile (`pictureEdge`), so a part of it fills a tile.
  WHAT EACH PART IS THERE FOR, each found on a picture and now a test:
  - One colour only (the first cut): the clock in a menu bar kept half a screen of nothing, and a
    barcode's stripes, each one colour, went as margins and left the label's text.
  - A line that is its neighbour again: a solid bar went from its end, every column of it being
    the next one. Hence the margin SO FAR, kept sample by sample.
  - Thin crossings without the "margin follows" rule: a paragraph's one longest line lost its last
    letters ("in the firs"), a flyer's sentence its first ("ew in store from March") because the
    photograph under it made a line of text 2% of nothing. At 4% of the side an editor's two
    longest lines lost their ends.
  - Samples 16 apart: a sidebar's dim names read as nothing and lost their first letters. 8.
  - The margin following a line while something crossed it: the soft edges of the clock's letters
    led it away a step at a time, and the empty screen after the clock was no longer the margin.
  - Everything going (a solid mark alone on a page is a surface with nothing in it): taken again
    by rule 1 and 2 alone.
  NOT DONE BY A MODEL. What is blank is a fact about samples; the tower would cost a forward a
  picture (a sheet is 50) to guess at it. A front window on a desktop PICTURE is not found: nothing
  round it is margin, and a shot's record holds its window's name, not its frame.
- WHAT IT COSTS A MODEL (Anthropic's vision guide, read 2026-11-30: an image is 28 x 28 pixel
  patches after it is scaled to its tier's limits, 1,568 pixels and about 1,568 tokens before
  Claude 4.7, 2,576 pixels and 4,784 tokens from it; past 20 images in a request a stricter size
  limit applies to every one of them, tool results included). `omni-verify sheet <out.jpg>
  [--plain] [--whole] [--boxes] [--count N] <pictures, PDFs or folders>` draws one from files and
  prints both (`--whole`: nothing cut; `--boxes`: where each content was found):

  | pictures | columns, tile | sheet | tokens, standard / high-resolution tier |
  |---|---|---|---|
  | 8 of the bed's | 4, 382 px | 1568 x 852 | 1,566 / 1,736 |
  | 24 | 6, 252 px | 1568 x 1184 | 1,530 / 2,408 |
  | 46 (17 cut) | 7, 214 px (8, 187 whole) | 1568 x 1545 | 1,560 / 3,136 |
  | 20 PDF pages (all cut) | 4, 382 px (6, 252 whole) | 1568 x 1386 | 1,554 / 2,800 |
  | 16 full-screen frames (all cut) | 4, 382 px | 1568 x 1140 | 1,564 / 2,296 |
  | ten separate 800 x 450 pictures | | | 4,930, as ten images |

  The content is found in 1.2-1.7 ms a picture. The rows of six columns and more are 0.20.8's;
  what those pages are now is in the next section's table.
- WHAT IT COSTS OMNI (isolated renamed copy, Nano, the bed's 46 pictures and 4 scan pages, 41
  fed shots at 1920 x 1080; MCP over HTTP, nine rounds, each search with its sheet and with
  `include_images: false` turn about, medians):

  | answer | with its sheet | without | the answer |
  |---|---|---|---|
  | 12 pictures | 63 ms | 11 ms | 0.79 MB |
  | 20 pictures | 80 ms | 14 ms | 0.83 MB |
  | 46 pictures | 101 ms | 13 ms | 0.86 MB |
  | 16 screenshots | 128 ms | 23 ms | 0.67 MB |
  | 41 screenshots | 192 ms | 17 ms | 0.67 MB |
  | 4 scan pages | 50 ms | 10 ms | 0.36 MB |
  | 9 pictures among 12 results | 56 ms | 8 ms | 0.50 MB |

  REST, 20 pictures: 80 ms against 11 (its sheet is the MCP one byte for byte). `omni search` of
  20 pictures: 0.10-0.11 s against 0.02-0.03 s. Against the sheet before any cut (pictures made at
  their tiles' size, earlier the same day: 20 pictures 81-84 ms, 46 112-119, 16 screenshots 121)
  the cut costs nothing.
  - EACH PICTURE IS SCALED TO ITS TILE IN THE LANES THAT MADE IT (`ContactSheet.cut`, four at a
    time; `draw` then only places them). Made at twice their tiles and scaled in the one draw,
    one after another, the same answers took 67, 87, 116, 168, 232 and 53 ms: the draw alone was
    37-78 ms of a sheet in `omni-verify sheet`, and is 6-10 ms scaled plus 14-27 ms drawn. The
    same sheets, byte for byte (and by test, sample for sample).
  - A screenshot costs most: its frame is read out of the video (four readers).
  - 1,200 sheets served in a row: footprint 2,276 MB before, 2,339-2,353 MB on the way, 2,217 MB
    after. Nothing kept. No block of the main thread over 250 ms (hangwatch on throughout).
- GONE WITH IT: the ten separate pictures and their cap (`maxInlineImages`, "N more image results
  not inlined").
- NOT ON THE SHEET: a linked Mac's pictures (its results had no inline pictures before either).
- ContactSheetTests (19 then, 23 with the next section's): every tile on the sheet and none over
  another for 1 to 50 mixed shapes, as few columns as fit, numbers along the rows, each picture in its
  own tile under its number's plate with its name written and nothing set on the picture, a page
  kept in a narrow tile's label; which results go on it; and the cut: a window on an empty desktop
  and on a soft one, a screen under a menu bar, bars over and under a picture, a photograph, a
  chart's line, a scatter of points, a chart's bars, a barcode beside text, a page's number, a
  line wider than what is under it, one word on a page; and pictures cut ahead of the draw make
  the sheet that drawing them one after another makes.


## The served surfaces, reviewed for an agent's use (2026-12-02)

MCP, the `omni` CLI and REST read end to end against an isolated instance on a home of public
files (265 files: this repository, 16 papers, 18 paintings, decks and workbooks, two films, a
spoken note, a scan), each finding reproduced there on the build before and checked on the build
after.

- A PAGE SAID NOTHING OF THE NEXT ONE. The pool is cut at its depth, so a page that ended where the
  pool did read "20 more" and then nothing, where a search by meaning ranks every file there is.
  `poolSummary(deeper:)`: the count is a floor ("20+ more") and the next `offset` is named while
  one is taken. `--json` and `/v1/search` carry `more` (`ranked` is the pool's depth, not how many
  match).
- `sort: date` PAGES WERE SORTED OUT OF DIFFERENT SETS. The pool grew with the offset (top_k +
  offset), so offset 20 put the newest of 30 first and offset 30 the newest of 40: rows repeated
  and went missing. `poolDepth`: a date sort orders the top `summaryPool` matches whatever the
  page, for the tool and for `/v1/search`, and a page past the set says so.
- WEAKER MATCHES WERE JUDGED PER PAGE in the JSON rows (the text judged them over the pool): a
  second page's rows were weak or not against that page's own best. One fold over the pool, both.
- A LINKED MAC ANSWERED EVERY PAGE WITH ITS TOP RESULTS, numbered from 1. It gets the same
  `offset` into its own ranking, numbers on from it, and a Mac with nothing past the offset is
  named ("No more results at offset N on: ..."). Linked Macs are asked beside this Mac's search,
  not after it. `macs: ["none"]` is this Mac only, as `[]` is and as `omni search --macs none` sent.
- `read_file` CUT A PAGE WITHOUT A WORD. `next` named the unit after, so the rest of a page or a
  line longer than `max_chars` was skipped by an agent that read on. One page or line longer than
  the default now comes whole (up to 20,000 characters); a `max_chars` the caller chose is kept to
  and the cut is said, with where to read on ("page 3 is cut at 1,000 of 4,249 characters (max_chars
  up to 20000 reads more of it)", `cut` in `--json`). `offset` with `page` or `line` is refused: it
  was taken over them silently.
- `search_inline` READ ITS PATHS AS TYPED: "~/Documents/a.pdf" and a path with ".." named no
  indexed file and the answer was "no passages matched". Read as `read_file` reads a path; a
  relative path is refused. A scope too wide to rank (`inlineScopeLimit`) is an error that says so,
  not an empty answer (`rankChunksInScope`).
- THE CLIPBOARD HISTORY ANSWERED BY PATH. `search` and `read_file` held it back; `file_status`,
  the content keys, tags and pooled vectors answered for whatever path they were given, a
  `search_inline` scope of `~` covered it, and `ocr` and `tag_image` opened a clip by its path.
  Every by-path read goes through `EngineServingBackend.served`, the inline scope takes
  `excluding:`, and `pathAllowed` refuses the folder.
- A CALLER ON THE NETWORK LEARNED WHAT IS ON THE DISK. `file_status` answered "no such file", "a
  folder" or "outside the folders" for any path, which between them say whether it exists. With
  the server open to the network (not the local scope, not the CLI's socket) a path outside the
  indexed folders is "NOT indexed: outside the folders Omni indexes" and nothing more.
- `file_status` SAID "indexing now (16 of 16)" OF AN INDEX LONG FINISHED: the first request of a
  burst was handed the snapshot the last burst left, minutes old. `RecentValue.maxAge` (5 s): past
  it one caller waits for a fresh value and the rest of its burst get the old one meanwhile.
- `list_sources` WALKED THE PHOTOS ALBUMS ON THE MAIN THREAD (1,042 of 1,096 samples of the call
  inside `PhotoLibrary.albums()`). The folders and sources are read on the main actor, the albums
  on `ServedWork` after it: the main thread idle in 1,520 of 1,522 samples, the call 30 ms as before.
- REST: `offset` past 200 is a 400 (it was clamped, and offset 500 answered as offset 200); the
  response is serialized on the handler's task (gzip over a sheet of pictures held the one network
  queue of every connection); 202 and 403 have their reason phrases.
- CLI: `--` ends the options (`omni search -- --force flag`; it was joined into the query); an
  answer that is not a tool result (the server's own 400, an envelope with no result) exits 2 with
  what the server said (it printed nothing and exited 0).
- The descriptors are built once (`allTools`, `loadingTools`): every `tools/call` reads its tool's
  schema to check the arguments, and made all eleven to read one. `ocr` pages carry `page` from 1
  beside `index` from 0; a search of scans says that `ocr` reads their pages.
- REST READ A VALUE OF THE WRONG TYPE AS ABSENT. `{"top_k": "3"}` answered with twenty results,
  `{"group_duplicates": "false"}` grouped, `{"min_score": "high"}` searched with no floor and
  `{"folder": 7}` with no scope, each a 200, where the tool refuses the same slip by its schema.
  `/v1/search` checks its own fields by that schema and that check (`SearchAdapter.ownSchema`,
  `MCPAdapter.invalidArgument`; `top_k` and `offset` keep their wider ranges here), and
  `SearchArgs.filter` refuses a `min_score`, `folder` or `folders` of the wrong type on every
  surface. `max_snippet` past 2,000 is a 400 as it is for the tool (it was cut to 2,000 unsaid). A
  null is absent, a date is still epoch seconds or ISO 8601, `sort` in any case.
- A DOCUMENT THAT WON BY A PAGE'S PICTURE SHOWED THE PICTURE'S TAGS: "clubs, roster, tablename,
  referees, names" under the Numbers sheet that holds the rating asked for. It shows that page's
  words, as a picture with text shows its text: the best of the file's other rows at the same
  page (`textChunk(of:vector:besides:at:among:)`), through the passage step, and that row's stored
  opening where the step leaves it. "chess rating of Lena Hofmann" now answers with "Club members
  Name | Rating | Joined ... Lena Hofmann | 1655 | 2022". A page with no words (a slide that is
  only a picture) keeps its tags. Served surfaces only; the window's rows are as they were.
- Checked again on the final build, an isolated instance on the generated bed: eleven tools,
  eleven `omni` commands; one query through MCP, `omni` and `/v1/search` gives the same files in
  the same order, `omni`'s text the tool's text and `omni --json` the REST body (6 of 6 once each
  had been asked once: a first ask can show less of a long chunk than a later one, the passage
  budget); three pages of five are the page of fifteen on MCP and REST; every route answers a bad
  call in the shape of the API it follows. `agenteval.py load`, 16 clients: 566 searches/s, p50
  27 ms, p99 57, no errors, `initialize` 0.5 ms beside them.
- Measured, the build before against this one, both launched fresh on the same files and asked
  the same requests in turn (`ab.py`, 300 a case, p50 before / after): `search` of a query neither
  has seen 10.9 / 9.9 ms (after is faster by 1.1 ms in the paired median of each of three runs;
  p90 34-49 / 32-47, p99 106-158 / 104-157), of a repeated one 6.4 / 5.2, `/v1/search` 8.6 / 7.5,
  `tools/list` 1.56 / 1.51, `initialize` 0.41 / 0.41, `file_status` 0.42 / 0.39, `search_inline`
  34 / 34.
- BOTH ARMS FROM THE SAME START, OR THE TAIL IS THE CACHE'S. The passage step keeps the windows it
  has embedded, and an instance that had answered some ten thousand searches was compared with one
  just launched: the new build read p90 47 ms against 14 and p99 136 against 50, in the passage
  step alone (`passages ... total=` in the perf log: 0.3 windows a search against 0.9). Launched
  together and asked the same unseen queries, the two logs' passage steps are the same line (p90
  31 ms, p99 132, 1.35 windows a search). A fixed query list is also only new once: `SALT` makes
  another.

## The performance pass of 2026-12-02

Han: "fix all the performance issue, make every thing runs 100x faster without compromising any
features, quality, uiux or breaking anything". Reviewed: the store's write and search paths, the
indexer's host work, the readers behind `read_file`, the served surfaces under load, the main
thread. Each change below was measured against the committed build, arms in turn; what did not
move is listed too. Nothing here changes what is indexed, ranked or shown.

WHERE THE TIME IS. Indexing 265 files (4,695 texts) from nothing: 93.7 / 94.1 / 96.1 s before,
91.7 / 93.7 s after (a third run of the new build beside the test suite read 106.0 s). The pass
waits on the GPU: a sample of the process is the host parked on it, and the process's own GPU time
(`gpuq.py`, what Activity Monitor reads) is 91.0 s of the 101.4 s from launch to the pass's end,
89-98% in each ten seconds after the first (91.6 of 100.3 s on a second run). "The kernel
review" put text at ~20 of the GPU's ~28 TFLOPS already. So no host fix moves it, and
half of a new query's 10 ms is its embedding (the same query again is 5). The hundredfold is where
work was being repeated, not where the model runs.

- A DEBUG LEVER READ FOR EVERY VECTOR POSITION. `ProcessInfo.processInfo.environment` builds a
  dictionary of the whole environment at each access, and `OMNI_FREE_AUDIT` was read that way each
  time a position was handed out, with seven more levers a search or a write: 939 of 2,261 samples
  of `replaceMany` in the old build were that getter. `VectorStore.env` is `getenv`. Writing the
  benchmark's million-row store: 21,766 -> 38,504 chunks/s (43.5 -> 24.6 s; three rounds in turn,
  21,408-21,994 against 37,582-38,529). Re-indexing changed files under a search every 50 ms:
  1.64 -> 1.32 s, the searches' p95 21.6 -> 18.5 ms.
- `read_file` READ THE WHOLE FILE AGAIN FOR EACH STRETCH. A deck or workbook was unzipped and
  parsed, a Numbers document drawn by the helper, a PDF opened and its first page read to tell a
  scan, a source file split into lines, per call. The last few are held (`RecentReads`: by path,
  modified time and size; `HeldPDF` its page count and the pages read, `HeldText` its lines), a few
  megabytes, let go after two minutes. The next page of a Numbers workbook 617-658 ms -> 0.78 ms,
  of an xlsx 1.37 -> 0.62, of a pptx 0.90 -> 0.47; a PDF's pages read again 20.5 -> 1.2 ms; a
  600 KB source file by line 15.0 -> 1.2 ms. A changed file is read again (TextSliceTests).
- THE TOOL DESCRIPTORS WERE BUILT PER CALL (above), and gzip ran on the network queue: eight
  keep-alive clients on one repeated query 413 -> 635 requests/s (p50 19.2 -> 12.5 ms, four
  rounds); on a new query each time 148 against 160, which is the GPU's.
- THE ORPHAN LIST WAS REBUILT THROUGH SETS on every write that touched a slot (a set of the whole
  list to add one, a hash of every orphan to drop none). The list is ascending and unique: each
  touched slot is looked up in it and one linear merge writes it, only when a slot really enters or
  leaves. Not visible on the benchmark's store, which has no orphans; on the bench index's 3.77M
  the merge was 40-49 ms after any write ("Heavy CRUD review"; not re-measured here: that index is
  on a volume this Mac did not have).
- TOMBSTONES AS A FLAT MASK in the two loops that visit every row (the per-file reduction, the
  known-files pass): a hash probe a row from the first tombstone on. `knownFiles` reads each file's
  facts once (one live row a file through the dense file-id mirror), not every row's.
  VectorStoreReducerTests: no tombstoned row wins, 400 random trials against the old loop.
- HEX BY TABLE (`StoreSchema.hex`) for chunk keys and content keys: 16 `String(format:)` a key.
- A PDF's PAGE STARTS AS A RUNNING COUNT (`text.count` a page walked the text so far: quadratic in
  pages), a flush sorted by lengths counted once (`sortByLength`: a count is a grapheme walk, and
  the comparator made two a comparison), the mel filterbank summed over each row's own span (the
  same bits: the terms left out are the +0.0 a zero weight gave; a non-finite spectrum takes every
  bin as before), the row stamp handed its array (a copy of 56 bytes a row was made inside the
  hold). Each is exact, by test where a test could tell (OfficeDocumentTests, TextSliceTests).
- THE MAIN THREAD: a copied picture is encoded off it (`ClipboardMonitor.Reading`: a TIFF was
  made a PNG there for every picture any app copied, and one that text wins over was read and
  thrown away), `list_sources` walks Photos off it (above), the sidebar's folder symbols are
  cached, and the served searches' history is saved at a pace set by what a save costs (20 times
  the last write, 2 to 60 s).
- A PASS OVER UNCHANGED PICTURES ASKED EACH ONE FOR ITS SCREENSHOT MARKER. A wave's pictures are
  put screenshots first (`indexingOrder`), the marker is an extended attribute, and `getxattr` is
  12 us a file whether the attribute is there or not (100,000 files: 1.2 s, where `lstat` is
  1.0 us). It was asked of every picture in the wave before the pipeline found the file unchanged:
  14.5 us a file of a pass with nothing to do, where text cost 3.8, at every launch and every
  restart of a pass. `passbench` never saw it: its files were text. Now only a file with work is
  asked (`passesOver`, the pipeline's own verdict, made once for the order and once in the
  producer), and the work keeps the order it had (IndexingOrderTests: 200 random choices of the
  files passed over against the old order). The same verdict is made BEFORE the decode estimate
  and the byte budget, which a file passed over never uses: an extension read through NSString
  and one more turn of the pipeline's lock a file, for every kind.
  `omni-verify passbench <model> <n> [images|text] [passes]`, old and new in turn, twice:
  20,000 pictures 0.29 0.29 -> 0.08 0.08 s by the order alone; 100,000 pictures 0.39 0.39 ->
  0.25 0.25 s by the verdict's place (30 passes each, medians), so 1.45 -> 0.25 s in all, 14.5 ->
  2.5 us a file; 20,000 text files 3.8 3.9 -> 2.2 2.2 us a file. A sample of what is left: the
  walk itself (`open`, `getattrlistbulk`), the hand-off between the pipeline's two threads, and
  path hashing, none of it over a few tenths of a microsecond a file.
- A LAUNCH ASKED FOR ITS MODEL 230 MS AFTER IT COULD HAVE. The app's model is made 75-90 ms after
  exec and asks for its load there, in a task on the main actor, which AppKit holds until it has
  finished launching: `launch bootstrap` came at 300-350 ms (the main thread in `finishLaunching`,
  under `_customizeMainMenu` and `_addTextInputMenuItems`, loading the Writing Tools library for the
  Edit menu). Everything of the load began there. What the load is, from its own lines now in the
  perf log (`engine-init weights ..., then ... for the tokenizer`, `engine-selftest ...`): the
  weights 79-97 ms (1.9 GB, read and evaluated); the tokenizer 225-233 ms in a launching app and
  185-196 alone in a warm process, all of it the tokenizers library deserializing tokenizer.json
  (128,000 tokens, 280,000 merges; `ModelWrapper`'s untagged enum read twice), beside the weights
  and so the longer of the two; then the media self-test, 295-327 ms: six tower forwards and the
  first use of every kernel they need.
  The load needs nothing of the app but its settings, so it begins when the model is made
  (`OmniEngine.loadAhead`, registered before `AppModel.init` returns; `loadValidated` takes it once,
  when it is asked for the same directory, towers and self-test, and waits out and lets go one
  begun for anything else before loading its own: LoadAheadTests). Same load, same order inside,
  same self-test and reload. A second copy of the app leaves at `willFinishLaunching` through
  `finishQuit`'s `_exit`, now with the read under way: read off the quit path, which waits for
  nothing of the engine, and not run (a second copy on one index is the installed app's case).
  `Tools/agenteval/launch-probe.sh <bed> <new scratch> <renamed app>`, the first answered search
  from exec, builds in turn (Nano, the eval bed's index, M4 Pro):
      as released                        864 859 867 874 871 ms
      the whole load begun ahead         660 659 655 655 660
  (An earlier pairing, the tokenizer alone begun ahead against the whole load: 753 754 749 751 755
  against 691 690 673 665 669.) The window is on screen 28 ms later for it (329 -> 357 ms, four
  launches each) and the store's open 55 (326 -> 380): the weights are read while AppKit launches.
  What is left is the tokenizer's 250 ms and the self-test's 300, and the store's open, which still
  waits for the main actor (an index that opens in 20 ms, open at 380).
  NOT DONE, the self-test after the app is ready: text never computes the cold-load NaN and
  `recoverMediaPath` is the cure in place, so a launch could answer text 300 ms sooner with the
  media paths held behind the probes. The order of a cold process's first forwards is what the
  NaN's measurements were taken under (~1 process in 50, rates that swing between sessions), a
  failed probe cannot be produced on demand, and a first query would wait behind a probe in the
  gate all the same.
  NOT DONE either, the self-test beside the tokenizer's parse instead of after it: the probes use
  no token, but the engine exists only once it has its tokenizer, so this is an engine that waits
  for its tokenizer at first use. ~135 ms by arithmetic (the load ends at the later of the parse,
  225, and the read and the probes, 90 + 300), not measured, and it moves the probes' place among
  a cold process's first forwards as well.

NOT MOVED, with the same stores in both arms (three rounds, medians, 946,568 rows): bulk delete
3.78 / 3.78 s (searches p50 10.9 / 9.4, p95 110 / 101), folder removal 1.14 / 1.15 s (p95 56 / 77,
runs 55 86 56 against 68 77 94; worst search 99 / 103), kind removal 0.95 / 0.95 (p95 51 / 52),
reclaim 1.35 / 1.34 (p95 49 / 48), idle search p50 9.8 / 9.9. What a search waits in those four
is a slice at its budget (`bulkSliceBudget`, 100 ms: "Heavy CRUD review"): worst search 111-125 ms
in the delete, 91-115 in the folder, 99-109 in the kind, on either build.
`list_sources` is 29-31 ms a call where a search is 4: all of it PhotoKit, asked which albums
could still be added (a fetch a collection for its count), with Photos access and no album to
offer just the same. It runs off the main thread on one of the served queue's four slots, and a
caller asks once a session, so a list a second old (`RecentValue`) would spare only a burst; left.

THE ONE SLOW SEARCH OF A RE-INDEX WAS THE STAMP'S msync. Re-indexing 5,000 changed files under a
search every 50 ms, one search of each run waited 63-143 ms on both builds (committed 82 126 87
133, this pass 143 118 137 63: the first three rounds read as a regression, 87 against 137, and
were not one). `OMNI_SEARCH_TIMING=1` names it. The new rows go into positions the old ones freed,
inside the file's covered prefix, each owing its blob until the file is synced; two seconds after
the write the coverage stamp syncs the whole mapping INSIDE its hold: "[stamp] msync 114.2ms +
clear reuse 11.8ms (on the store queue)", and the search behind it logs a lock wait of 125.7 ms.
The pages it writes are the pages the write dirtied, so the hold follows the input, which is the
one rule the store's queue has.

`flushVectorsAhead`: the stamp's caller, already inside the write gate and off the queue, syncs
the mapping first, and the stamp's own sync then finds nothing to write (62-139 ms off the queue,
1.9-3.6 ms on it). That sync stays where it was and is still what the blobs' drop answers to:
what is known durable, and when, is unchanged. Made only with a reuse owed: rows new to the index
reach the file inside the stamp (`extendFileCoverage`), where a flush ahead finds nothing of
theirs. Three rounds in turn against the committed build, same packed store: the worst search of
the re-index 79 73 89 -> 24 20 27 ms, p95 22 33 27 -> 16 16 23, the re-index itself 1.64 -> 1.29 s;
the other cases as above. FreeListTests drives the timed stamp with a reuse owed (one flush
ahead, the debt settled, a kill, the reopened index whole) and with nothing owed (no flush).
Left as it is: the advancing stamp's hold for rows new to the index, 45-100 ms per 50,000 rows
("[stamp] coverage 59.5ms covered=50000"), which a pass at the model's speed meets four times an
hour and which already stands down for a search (`yieldToSearchLocked`).

THE FIRST SEARCH OF A NEW INSTALL WAITED FOR METAL'S COMPILER. Seen as one search of 612 ms
straight after a first pass, beside 15-22 ms for the next ones, in some runs and not others. Read
from its stack (`sample` over the search): `reduceTopKGPULocked` -> `Scatter::eval_gpu` ->
`Device::build_library_` -> `newLibraryWithSource`, waiting on the compiler's queue. MLX builds
its kernels from source at first use in a process (indexing, sort, arange, the elementwise and
copy kernels by type: `jit_kernels.cpp` is what the package compiles), and Metal keeps each result
on disk under the app's bundle id, so a later launch reads them back in a millisecond or two.
With the test copy's own cache moved aside, which is a Mac that never ran Omni, it is there
every time: first search after the first pass 667 ms, the next 21, and 22 on the second launch.
NOT ESTABLISHED: why it came and went between runs that shared a cache (3 slow of 11; the cache's
file was rewritten during one of the slow ones). A kernel variant only some runs reach (the
tombstone mask, say) and a cache entry lost between runs that were killed rather than quit would
both read this way.

Launch already warms the scan with one search of zeros, and on an empty index that search
returns at its guard. `VectorStore.warmScan` is that search as a store function, shaped as a typed
query is, and `warmScanOnFirstRows` owes it to an index too small at launch: made behind the
first write that leaves two files, off the search's path (627 ms of compiling there, during the
pass). THE SHAPE DECIDES WHAT IS COMPILED: a first version asked for ten results over the first
sixteen rows, where the keyed selection is never evaluated (as many results as files), and left
441-450 ms to the first real search; one result, with the media lift, leaves 113. What is left
(a sample again: `get_sort_kernel` and a scatter) is MLX's sort kernel, which is compiled per
size class of the array it sorts (128, 256, 512, 1,024 elements, then the multi-block set): a
search after the file count has entered a new class waits some 60-100 ms once, on a Mac that has
not seen that class. Not chased: it is five kernels in the life of a Mac.

A SERVED SEARCH DREW A NUMBERS DOCUMENT TO FIND IT HAD NOTHING TO SHOW. Every eval query asked
once of a fresh instance: 3 or 4 of 195 took 560-670 ms beside a p50 of 8. Not Metal (no compile
in a sample of them, and the same with the cache kept): `passages hits=1 shown=0 windows=0
total=595ms`. The hit was a Numbers sheet's PICTURE row (kind scan in a document, which
`fileKind` shows as text); the passage step asked for its words, recovering a document's words
reads the document, a Numbers document is read by drawing it (the helper and Quick Look), and no
piece is filed under a picture's key. So the row was marked unrecoverable and the next picture
row of the same document drew it again, once a row. A picture row also took the first place in
the passage budget from the text hit after it.
- `ChunkAnchor.kind`, read with the anchor (`chunk.kind`): only a text row is asked for its words,
  in `PassageRecovery.anchors` and in `Indexer.recoverChunkTexts` itself. A deck's and a pictured
  PDF page's rows were read the same way for nothing (a millisecond, and up to sixty pages cut
  twice).
- NO SERVED SEARCH WAITS FOR A DRAWING (`recoverLater`): a text row of a Numbers document nobody
  holds keeps its stored opening this once, the document is read behind the request on one queue,
  and the next request has the passage. `search_inline` waits, as it did: it was given the file.
  A document's recovery goes through the reads `read_file` holds (`TextSlice.held`), so finding
  one and then reading it draws it once.
- Old and new in turn on one index, twice (195 searches each, `Tools/agenteval/cold-probe.sh`):
  p50 8.4 8.5 -> 8.6 8.8 ms, p90 52 53 -> 39 42, the worst 651 638 -> 105 115, searches over
  120 ms 3 3 -> 0 0. The new build with Metal's cache moved aside as well, a Mac that never ran
  Omni: none over 120 ms, the worst 107. OfficeDocumentTests: a picture's anchor recovers
  nothing and reads nothing, a served request for a sheet's words puts one reading off and the
  next has every passage, a held document is read at once.

QUALITY, MEASURED ON THIS MAC. The volume with the eval bed and the bench index was not mounted;
the bed is generated (`omni-verify evalbed <dir>`: 239 files in 17 s), so the 155 queries ran
here, the committed build against this one, each on an index it built itself: R@1 0.8323, R@5
0.9484, R@10 0.9677, MRR 0.8913 on both, every tag's row equal (deck, deck-pic, sheet and numbers
1.000), every query's rank equal and its top result the same. Below the top two indexes are not
one list: 43 queries differ somewhere in their ten between two indexes this tree built, 26 and 33
between the committed build's and each of those. So builds are compared by the scores, and by
`searchreal` on clones of ONE index: the four digests equal between builds on an eval index
(3,363 chunks: 42f9e33a94e00cf2 f4fe9697d0fe4c13 5eee0ba9bc5060cb c240aebe3f1984fd) and on the
README's demo home (4,799: 5678b6c1b146a5d2 c0c5f2ca1a4803c1 d40bf055fa1a9b49 1e87fe0c9597be5a).
Small and a store of the bench index's size were run afterwards: the next two paragraphs.

SMALL, ON THIS MAC. The model was not here; the app's own download fetched it (`omni-verify
fetchmodel small <new dir>`: the released merged export, 3.12 GB in 125 s, no `adapters/` beside
it). Text parity against the fixtures: worst cosQ 0.99994, cosP 0.99992, every token id equal,
the same on the committed build. The eval, each build on an index it built itself (264 s to index
the bed's 239 files on either): R@1 0.85, R@5 0.97, R@10 0.99, MRR 0.911, file R@1 0.87 on both,
every tag's row equal, every query's rank and top result equal (8 queries differ below the top
between the two indexes, as two indexes of one build do). `searchreal` on clones of ONE Small
index (3,384 chunks): af229d981396acc4 72c8996530da0ba9 0ce2358d9928acdb 7becf8d1b3ab0c3f on both.
A launch to its first answered search (`MODEL=<small> VARIANT=small launch-probe.sh`, builds in
turn, a copy's first launch left out):
    as released                        1302 1301 1306 1312 1308 ms
    the whole load begun ahead         1060 1061 1059 1062 1057
SMALL'S SELF-TEST IS 662 ms OF THAT, twice Nano's, and all of it is the probes' own forwards.
`omni-verify firstforward <model> [text|media]` (new: an engine with no self-test, a cold process
an order, three processes each) reads a first query at 15 ms (Nano) and 18 (Small), 3 to 13
after, whichever comes first; a picture 75 then 49-56 ms (Nano), 173 then 163 (Small); a sound
50 then 34, 76 then 43. Three pictures and three sounds are the 300 and the 660: nothing is
read late and no first forward pays for the rest. So text could answer 300 / 660 ms sooner with
the probes behind it, as "NOT DONE" above says, and the reason it is not done stands: the probes
would move among a cold process's first forwards, and the fault they catch cannot be made to
happen. Looked for here, `nansweep` over 160 cold Nano processes (150 of 8 pictures, texts and
sounds each, 10 of 30): none non-finite, so there was no caught process to prove a new order
against. `--tag` on `omni-verify eval` is a FILTER on the queries' tags, not a label for the
run: `--tag small-new` scored no query and printed an empty table after 264 s of indexing.

AT 9.5M ROWS, ON A STORE WRITTEN FOR IT. The bench index is on a volume this Mac does not have,
and `omni-verify bench` stops at scale 1 (250,000 files). `omni-verify benchstore <new dir>
[scale]` (new) writes the benchmark's store at any scale through the store's own writes
(`replaceMany` 2,048 files a call, content keys recorded, coverage run to its end, packed,
audited) and leaves `index.sqlite` for `mutbench` and `searchreal`. Scale 10: 2,500,000 files,
9,470,938 rows in 360 s (26,300 rows/s), 19 GB (vectors 14.5, SQLite 3.2, the 1-bit replica 0.9,
rows 0.6), open 1.4 s. `mutbench --crud`, a new clone an op, the committed build then this tree,
a search every 50 ms throughout (the op; searches p50 / p99, and how many of them over 250 ms):

  | op                              | committed                  | this tree                  |
  |---------------------------------|----------------------------|----------------------------|
  | probes only (`idle`)            | - ; 82.3 / 98 ms           | - ; 35.7 / 53              |
  | 5,000 files re-indexed          | 11.9 s; 30.5 / 183         | 8.2 s; 29.2 / 90           |
  | 2,000 files renamed             | 7.0 s; 69.2 / 205          | 5.1 s; 30.1 / 61           |
  | 100,000 files deleted, one call | 30.3 s; 26.6 / 223 (1)     | 29.5 s; 21.7 / 146         |
  | the same, 5,000 a call          | 49.5 s; 30.9 / 304 (12)    | 37.8 s; 22.6 / 160         |
  | a folder of 312,500 files out   | 33.1 s; 35.1 / 318 (7)     | 30.8 s; 29.4 / 127         |
  | a folder of 39,000 files out    | 4.3 s; 82.2 / 200          | 4.1 s; 32.0 / 82           |
  | pictures turned off (312,500)   | 23.7 s; 32.7 / 224 (1)     | 20.4 s; 28.2 / 122         |
  | .json turned off (625,000)      | 50.5 s; 81.3 / 258 (6)     | 44.2 s; 39.0 / 147 (2)     |
  | `knownFiles`, three times       | 0.27 s                     | 0.10 s                     |

  Every run's audit clean (three rounds, the last shown). A round before the two changes below
  had the builds level on every row but the last (idle 84.5 / 82.3 ms, the re-index 12.9 / 11.5 s,
  the 100,000 deleted 30.4 / 31.6 s, .json off 50.9 / 49.2 s): at this size the difference in
  the table is the vector file read ahead, for a search's candidates and for a delete's kept
  vectors. The probe asks for 10 hits; the list's 120 are below.
  `delfolder` picks "the largest folder" by a path's first four parts, which on `/bench/tN/sM/f`
  is one file: name the folder (`--crud delfolder /bench/t3`).

THE GATHER ON COLD PAGES. An idle search of that store read 82-85 ms on either build where the
same search under a long write read 26-30. `OMNI_SEARCH_TIMING=1`: 57 of the 78 ms are `gather`,
the exact rescore's 2,048 candidate rows copied out of the mapped vector file. The probe's 64
queries come round again inside a long op and find their rows in the page cache (gather 1.0 ms);
a query not asked before finds none, and each row is a fault that waits for the disk. "Search
while long files stream" and "Heavy CRUD review" met it as a cold clone's cost (63 and ~75 ms)
and read the file first; the app reads it at launch too (`prefetchVectorFile`). So this is every
new query on a Mac whose memory does not hold the vector file, the searches before a launch's
read ends, and every tool on a clone. The copy ran on `min(8, C / 512)` threads, four here: four
reads in flight on a disk that answers hundreds. The gather of one search, a new clone a run,
median of 63 new queries, then of ~170 repeated ones:

      4 threads copying (as it was)                 57.6 ms cold    1.0 ms warm
      8                                             31.0
      14, every core                                22.0            1.0-1.1
      reads started first (F_RDADVISE), one thread  13.5            2.9 (1.7 of it the calls)
      started from every core, behind a sample      14.0            1.1

  NOW (`Vec16Buffer.readAhead`): sixteen of the candidates' pages are looked up (`mincore`); where
  one is not resident, every candidate's read is started with F_RDADVISE from every core, one
  call a run of adjacent pages; and the copy runs in blocks of 128 rows on every core, as the
  CPU's scan already read them (`OmniCompute.bf16Scores`). A resident sample starts nothing: a
  call for a resident page is 0.8 us, 1.7 ms a warm search for 2,040. The 14 ms left is the disk,
  2,040 reads of 16 KB at about 150,000 a second. MADV_WILLNEED is not this call: on Darwin it
  reads its range before it returns (the mapping's own comment). The host reducer's rerank
  (`rerankLocked`) copies its rows on one thread as before: it is the fallback for a mask that
  could not be built, and a search scoped to a folder, a kind or a date takes the candidate path
  above (`MUT_FOLDER=/bench/t3` on the probe, 120 hits, a new query: 90 -> 51 ms; repeated 32 on
  both).
  A whole search on a new clone: 85 -> 40 ms for a new query (coarse 14-16, gather 14, the
  snippets' own cold reads 8), 22-24 ms repeated on both builds. AT THE APP'S 120 HITS
  (`MUT_TOPK=120`, new on the probe: 7,680 candidates and twelve times the snippets): a new query
  163 -> 105 ms (coarse 23-25, gather 90.5 -> 31, snippets 44), repeated 32-33 on both (coarse
  16-20, gather 3-4, snippets 3.4). Digests equal on five indexes,
  the 9.5M-row store among them (7b87f1164e8e9d53 50c36069ec328699 312025895de2c237
  af64150ec5259f4a; `searchreal` repeats ten queries, so its p50 there, 7.7-7.8 ms on both, is the
  warm one). VectorReadAheadTests: a new clone of a 96 MB file is cold, its reads arrive without
  being waited for, a resident sample starts nothing; with the F_RDADVISE call taken out the test
  fails on both counts.
  THE VECTORS A DELETE KEEPS were the same reads, one at a time, inside the hold. A delete handed
  over 5,000 files a call put 11-15 searches of ~500 past 250 ms (worst 370) on both builds, where
  one call of 100,000 had none or one. `[delslice]` under `OMNI_SEARCH_TIMING=1`: a call's first
  slices cost 0.2 ms a file, some 0.4-0.6 (`contents=286ms` for 511 files, a slice sized from a
  cheaper one), and its later ones 0.04. `keepReleasedLocked` keeps up to a cache's worth of the
  vectors a call releases (16 MB, 10,900 of them: a content that comes back is not embedded
  again) and copied each from the mapped file as its row came, a fault a vector, in every call.
  Now the rows are read first, their vectors' reads begun together (`readAhead`), then copied.
  Committed against this tree, the op and the searches meanwhile (p50 / p99 / worst):

      100,000 deleted, 5,000 a call   49.6 s; 31.6 / 306 / 352 ms, 13 over 250    38.5 s; 22.4 / 142 / 177, none
      20,000 deleted, 500 a call      17.6 s; 28.3 / 175 / 177                     13.2 s; 25.8 /  60 /  71
      100,000 deleted, one call       30.9 s; 25.6 / 171 / 208                     29.3 s; 23.9 / 164 / 242
      5,000 files re-indexed          11.7 s; 30.6 / 155 / 169                      7.9 s; 29.3 /  88 /  99
      2,000 files renamed              7.0 s; 75.0 / 152 / 190                      5.1 s; 30.3 /  61 /  63

  THE REUSE LOOKUP (`vectorsForContentKeys`: a flush's unique chunks asked of the store before
  they are embedded) had two such waits inside its hold, a key after a key: the key in SQLite
  (the key index's leaf, then the content's row), then its vector. `mutbench --crud reuseread
  120 256` (new: 120 calls of 256 stored keys from all over the file, 20 ms apart; `MUT_NOPROBE=1`
  for the calls with nothing else on the queue; `[reuse]` under `OMNI_SEARCH_TIMING=1` splits a
  call), a new clone a run, the committed build then this tree:

      a call alone                     46.5 ms, all of it the hold    10.8 (6.4 off the queue, hold 4.1)
      the same batches again            1.49                           1.57 (0.15 off the queue, hold 1.41)
      the 120 calls under the probes    9.2 s; searches p90 87, p99 97, worst 106 ms    2.2 s; 43, 53, 54

  By arm, a call's p50: as it was 46.7 ms, the keys warmed 34.0, the vectors read ahead 20.7,
  both 10.6; so 17 ms of keys and 30 of vectors, now 5-6 (off the queue) and 4. NOW the keys'
  pages are read first, off the queue, on the warmer's four lanes (`PageWarmer.warm(contentKeys:)`:
  a prefetch; the lookup itself is the same statement on the queue), and the found vectors'
  reads are begun together before the copies (`readAhead`). The warm reads a sample of eight
  keys on one lane and stops there when they came back at the resident speed (under 25 us a
  key; one read from this SSD is 60 and up): every call's keys on the lanes cost 0.7 ms a call
  at rest, the sample 0.15 with the keys' hex decoded once where it was twice. ReuseLookupTests:
  the same answers warmed or not (stored, absent, empty and repeated keys; after a rewrite and a
  delete), the lanes run when the sample reads cold and only then; control: the lookup given
  its neighbour's key fails it.
  NOT A FILE'S OWN VECTORS (`chunkVectors`, a duplicate file's rows). `--crud longfile 1250` (new:
  a file of 1,250 chunks written, the index cloned again, its vectors read back as an edit reads
  them): 4.9-5.1 ms cold on the committed build, 5.0-5.5 with the read-ahead, 1.13 / 1.17 at rest.
  A file's vectors sit together and are read as a run. Tried, measured, taken out.

  THE SNIPPETS OF A SEARCH'S HITS were one statement a hit on the queue's connection: its
  directory, file, occurrence, content and snippet rows, 120 times for the list. 44 ms of a new
  query's 105 on a cold database at 9.5M rows, 3.4 warm, and 2.4 of the 5.2 ms a 120-hit search
  takes on a store of 18,961 rows. NOW `SnippetLanes`: four read-only connections read a list's
  worth at once, one read transaction a lane, from 24 hits: the list asks the store for 120 and
  a served search for 90 or more (its pool, three deep for grouping); under 24 the two read
  within 0.1 ms of each other (a 120,000-row store, a search by hits, own statement / lanes:
  4 hits 1.35 / 1.33 ms, 16 1.04 / 0.93, 24 1.14 / 0.99, 60 2.06 / 1.67, 120 3.30 / 2.45). The
  store reads the hits itself when a transaction of its own is open (`sqlite3_get_autocommit`),
  when the lanes are busy, shut or could not open, and any hit a lane does not find: a lane can
  cost speed and never an answer. 120 hits, committed against this tree, the gather included:

      9.5M rows, a new query    162 ms (coarse 24, gather 90, snippets 44)    67 (15, 31, 13)
      9.5M rows, repeated        33 (snippets 3.4)                             30-31 (2.0)
      18,961 rows                5.2 (snippets 2.4)                            4.1 (1.3)

  SnippetLaneTests: every hit's snippet and locator the same read both ways (text with quotes
  and a newline, pictures named by their file, a name in two Unicode spellings), again after
  writes made once the lanes were open (a file written again, new files, a delete), a lane
  asked for a row that is not there, a lane after its close. Control: a lane made to return
  other text fails the both-ways test, so the search under test does read through the lanes.
  IN THE APP, the build before the lanes and this one, each serving a clone of the eval bed's
  index: the 155 queries asked 868 ways (MCP at 10 and 50 hits and a second page, ungrouped,
  by date, pictures only; REST at 20 and 200). Every REST answer equal. 21 MCP answers differ,
  all in which weaker match shows a computed passage and which its stored snippet: the passage
  step works to a time budget, and two runs of ONE build differ the same way (17 and 37 of the
  868). With the passage lines taken out, none differs.

  THE FOUR CHANGES READ BY A SECOND READER (the read-ahead and its three callers, the lanes, the
  key warm, the lookup's new body against the committed one): no input found that answers
  differently, no race, nothing left open at close. Two things taken from it. A lane whose COMMIT
  failed would stay inside its read and hold the log's checkpoints back until the store closed
  (every answer still right, read by the store's own statement): a lane found inside a
  transaction is rolled out of it before its next read, here and in the warmer. And the tests
  could pass with the lanes answering nothing, so they count now: a search over the floor is
  answered by the lanes hit for hit and one under it by none (`laneAnswersForTest`), the warm's
  count is of keys a lane's statement stepped, and the contents a rewrite and a delete let go
  are asserted to come back from the kept vectors. Descriptors, which the lanes add to (two a
  connection): an instance serving the eval bed holds 42 after launch, 68 once every lane has
  opened, 84 with 16 keep-alive clients searching, of a GUI process's 256; a release build in
  use for hours holds 65.
  The final build against the one released, each from its own copy, in turn: a launch to its
  first answered search 888 890 897 898 -> 658 661 661 670 ms (Small 1,278-1,287 -> 1,047-1,056);
  a new instance's first 195 searches p50 8.2 ms, none over 120; the sixteen digests equal; the
  whole suite, both models, 1,171 run, none failed.

THE FIRST FIVE RUNS OF THAT EVAL HAD NO HELPER, AND SAID SO NOWHERE. `omni-pages` was not built
beside `omni-verify` in either tree, so the bed's Numbers documents had no words and its decks
no pictures: 0.7935 / 0.9226 / 0.9355 / 0.8532 on all five, `numbers` and `deck-pic` 0, equal
between builds and so read as a clean comparison. It is the trap "Decks and workbooks" records,
met again; it showed when the served probe, which runs in the app with its helper, found the
Numbers documents the eval had not. `omni-verify eval` now refuses to run without the helper
(`DocumentPictures.helperIsThere`). The probe against the eval on the final build: R@1 0.826 /
0.832, the same file for every query, the place different for three: two `long` queries whose
passage starts at the foot of the page before the fact's (the passage carries the page it starts
on: "Page 99" for a sentence on page 100; `search_inline` with `exact` says 100), and one `csv`
row the served passage places and the chunk's locator does not.

THE BENCHMARK'S STORE WAS WHATEVER A TIMER LEFT. The first comparison read bulk deletes 33%
slower on the new build (4.34 -> 5.79 s) and opens' row count 164 -> 378 ms. The engine was not
slower: the store was 2,762 MB against 2,026. Coverage's completion owes one repack, spent five
seconds later; on the old build that fell inside the write (the rows written after it stayed
unpacked), and the faster write closed the store before it fell at all. `store_build` now packs
the store before its close (`compact(minFreeRatio: 0)`), 1,950 MB on both, and every case
downstream measures the same store whatever the write's speed. Rows of `store_build` and of the
cases on its store from before this date were measured on the partly packed one.

LEADS, measured or read and not taken: the coverage stamp's cadence under a long write; the stale
sweep by path id; the split drop for files new to the index; a long PDF read twice (once for its
text, once for its pages' pictures: PDFKit's 2.4 ms a page beside minutes of embedding). And
COPIES OF MEDIA ARE STORED A FILE AT A TIME: a first pass over 100,000 pictures that are copies of
64 (`passbench ... images`, no model time after the 64) is 25.4-26.8 s, 0.26 ms a file, the
consumer in `replace` (two transactions a file and their statements compiled each time: `exec`
654 of its 3,102 busy samples, `persistSlotsLocked` 389, `upsertFileLocked` 263,
`prepareChunkInsertLocked` 206, `fileIDLocked` 171). The text lane writes its copies 256 to a
transaction (`stageStore`); the picture, audio and video lanes call `storeChunks`. Not moved
over: a hundred copies cost 26 ms as it is, a real picture's 0.2 ms of store is beside a tower
call of about a second for sixteen, and a staged write of pictures is written after a cancel
that the per-file write came before (`flushImages` drops its vectors on a cancel that shrinks
the index for that reason). And a
drift to decide: a Numbers sheet is embedded as a picture since 5796e67, where "Decks and
workbooks" says sheets get none.


## The sheet, after three agents used it (2026-12-03)

Han gave 0.20.8's sheet to three agents and brought back what they said. Each point was
reproduced first, on a folder made for it (578 files: 89 pictures each saved five more ways, at
JPEG quality 80 and 40, at half size as PNG and as JPEG, at a third; a 52 x 36, a 72 x 72 and a
128 x 32 mark and a 168 x 2400 page; seven receipts beside three chat logs that quote them and a
scanned PDF of six; ten fed shots, six of one window five seconds apart) through a renamed copy
of the 0.20.8 release and then through this tree, MCP over HTTP, Nano:

| asked | 0.20.8 | now |
|---|---|---|
| "invoice receipt Seoul hotel", 10: nine pictures and a chat log | no sheet | the nine on a sheet, by itself |
| "logo mark", 10 pictures | the 52 x 36 mark across a 382-pixel column, "PORSCHE" as "ORSCHE" | each mark at twice its pixels, whole |
| "photo", 30 pictures | one sheet, 6 columns of 252 | two sheets of 15, 4 columns of 382 |
| "photo", 50 pictures | one sheet, 8 columns of 187; a column reads 1, 9, 17, 26, 34, 46 | three sheets (17, 17, 16), 4 or 5 columns |
| "benchmark chart GPU throughput" in the screenshots, 9 | 9 results, five of them one window | 5 results, that window once ("6 near-identical files") |
| different pictures among those 30 and 50 | 11 and 15 | 14 and 19 |

- BY ITSELF AT HALF THE RESULTS (`ContactSheet.plan`). Every result a picture was the rule, and
  one chat log that quotes a receipt took the sheet from nine receipts: whoever looks for a
  picture mostly does not say `kinds`. Half or more are pictures, not any: a page of documents
  with a picture or two among them is a text answer, and a sheet is 0.3-1.8 MB nobody asked for.
  `include_images` given either way still decides. The schema said "every result is an image" and
  nothing of scans.
- THE LINE UNDER IT names both ways to see one whole: `read_file` shows an image and refuses a
  scanned PDF, so with a scan among them "a scan's tile names its page, and ocr with that as
  `pages` reads it" (`sheetLine`; the command line spells both as commands).
- FIVE COLUMNS AT MOST, THEN ANOTHER SHEET (`mostColumns`, `ContactSheet.sheets`). 0.20.8 went
  to eight columns and then cut every tile shorter. At 252 pixels two frames of one window could
  not be told apart, at 215 a picture with words in it could not be read; all three said so. What
  five columns of 304 cannot hold at 1,568 high goes on as few sheets as hold it, the answer's
  numbers in their order and as many on one sheet as on the next, each sheet under its own line
  ("Sheet 2 of 3: results 18 to 34."; REST `sheets`, each with its `results`; the command line a
  `picture:` line a sheet). Fifteen tiles at the least fit a sheet, so fifty pictures are four
  sheets at most. NOT a limit on how many go on it: the results a sheet left out would be names
  and five tags again, which is what the sheet was made to replace. And not fewer, larger tiles
  for a page that fits: nine full screens are 4 columns of 382 as before, and no tile of a sheet
  reads a 1920-pixel screen's body text (2 columns of 772 do not either). The row has the words
  that matched; `read_file` with `region` has the pixels.
  What an answer costs a model (`omni-verify sheet`, the eval bed's photographs; standard tier /
  high-resolution tier):

  | pictures | 0.20.8 | now |
  |---|---|---|
  | 12 | 4 columns of 382, 1,548 / 2,632 tokens | the same |
  | 30 | 6 of 252, 1,558 / 2,968 | 2 sheets of 15 in 5 of 304, 3,087 / 4,312 |
  | 45 | 8 of 187, 1,548 / 2,632 | 3 sheets, 4,607 / 7,336 |

  An agent that asks for fifty results pays for three pictures of them; the sheets are numbered
  runs, so it can also ask for ten and page.
- THE NUMBERS RUN ALONG THE ROWS AGAIN. The waterfall stays (Han's design: each tile under the
  leftmost column about as short as the shortest). In eight columns of uneven tiles a column read
  1, 9, 17, 26, 34, 46; in four of fifteen tiles it reads 1, 5, 9, 13. A column with nothing in
  it is taken before any other: under a mark 36 pixels tall the first column was still "about as
  short", and 2 went under 1 beside empty columns.
- A SMALL PICTURE AT NO MORE THAN TWICE ITS PIXELS (`Tile.ownWidth`, `enlarged`; 32 pixels at
  the least). A 52 x 36 mark filled its column at seven times itself, a blur the size of a
  photograph beside it. The tile is as wide as that allows and the label over it keeps the
  column's width; a sheet has no more column width than its widest picture can fill (six marks
  are one row of 1568 x 185 and 392 tokens, where they were two rows of 512-pixel blurs). A PDF's
  page has no pixels of its own and fills its tile.
- A STRIP SHOWN WHOLE. A tile was no shorter than a third of its width, so a 128 x 32 mark (a
  quarter) was cut at both ends to fill it. A picture whose WHOLE shape is shorter than a third
  keeps its shape, down to a sixteenth; the floor is for a page cut to its first lines, which
  has the page under them to show.
- A CUT EDGE FADES (`cut`). Where the content goes on past the tile (a page taller than one and
  a half times its width, a strip longer than sixteen) the edge fades to white over at most 40
  pixels and never over more than was cut, so a tile that shows a part says so. An edge that is
  the picture's own, or its content's, stays sharp (ContactSheetTests).
- A TALL PICTURE STILL GETS ONE AND A HALF TIMES ITS WIDTH. Asked for: cut at two thirds, the
  top. A scanned page and an upright photograph are 1.3 to 1.5 and would show their top half.
  What a tall screenshot got wrong was its pixels: made at the tile's plain long edge, a
  168 x 2400 page came 84 wide for a tile of 210 (`pictureEdge(count:width:height:)` makes its
  width what the tile needs, up to four times the edge).
- PICTURES STACK BY WHAT THEY SHOW (`ResultGrouping`, which the app's list shares: a JPEG and a
  PNG of one picture stack there too now). Near-identical was cosine 0.98 on the pooled vectors
  AND the same extension AND sizes within 10%, the guards a document needs (a draft and its next
  draft sit at 0.98). For a picture both are how it was saved: a frame of the screen history is
  as many bytes as the codec gave it (1.4 KB to 157 KB here for one window). Between two files of
  kind image the cosine alone. `omni-verify picturevecs` (the folder indexed as the app indexes
  it, a screenshot with its text; 549 pictures, 142 s):
  - A copy against its source, of 89: quality 80 at the same pixels 80 stack (8 under the
    guards); quality 40, 48; half size 23; half size as JPEG 20; a third 3.
  - Different pictures, 3,916 pairs: 20 at 0.98 or over, every one a frame of one window
    (0.997-0.9995) or a window in light and in dark (0.983-0.994). The highest pair that is two
    things, two terminals, 0.956.
  - Look-alikes: a diagram with one label changed 0.896, with a box added 0.894; a terminal
    scrolled 1, 5, 17, 33 lines 0.986, 0.983, 0.980, 0.978; one filling from 10 lines to 11, 12,
    15, 20, 30: 0.992, 0.991, 0.980, 0.974, 0.967.
  - The picture's vector alone instead of the pooled one: 83 and 22 for quality 80 and half
    size, 21 different pairs. No better; the pooled one is what the store already hands over.
  The threshold stays 0.98: 0.97 merged distinct figures on the 212k-file index when it was
  chosen, and that index is not on this Mac to ask again.
- NOT DONE, A COPY AT ANOTHER SIZE. "eagle", 10 results: three pictures in 0.20.8 and three
  now (four of the ten rows are stacks). The vector moves with the picture's size more than with
  what it shows: median cosine between two copies of one picture, by how each was saved,

  | | q80 | q40 | half | half JPEG | third |
  |---|---|---|---|---|---|
  | source | 0.994 | 0.982 | 0.966 | 0.962 | 0.947 |
  | half | 0.966 | 0.964 | | 0.983 | 0.964 |

  and of 534 files 46 have another picture nearer than any copy of themselves. Of all 1,335
  pairs of copies 31% are at 0.98, 51% at 0.97, 72% at 0.95: no threshold folds them that does
  not fold two terminals. Embedding the larger at the smaller's size would be a forward a pair
  on every search and still meets the JPEG's 0.98. What the agent asked for, a signature of the
  pixels, is the instrument that fits; it is not an embedding (Principles) and is a column
  written at index time (one migration). Han's to decide; nothing was built.
- NOT DONE, A TILE CUT ROUND THE WORDS THAT MATCHED. The text read from a screenshot is kept as
  lines, with no boxes; finding the line again is Vision on every tile of a served answer.
- WHAT IT COSTS OMNI (medians of nine, each search with its sheet and with
  `include_images: false` turn about; 0.20.8 / now):

  | answer | with its sheets | without | the answer |
  |---|---|---|---|
  | 9 pictures among 10 results | 58 / 56 ms | 6 / 5 ms | 0.37 MB |
  | 10 pictures | 41 / 40 ms | 6 / 5 ms | 0.53 / 0.53 MB |
  | 30 pictures | 60 / 81 ms | 7 / 5 ms | 0.74 / 1.36 MB |
  | 50 pictures | 67 / 114 ms | 9 / 7 ms | 0.80 / 1.81 MB |
  | 9 screenshots (5 now) | 122 / 89 ms | 4 / 3 ms | 0.50 / 0.48 MB |

  The first sheet of a new instance: 136 ms. REST, 30 pictures: 92 ms against 5.
- `omni-verify sheet` draws as many sheets as the adapters would (`<out>-1.jpg`, ...).
  ContactSheetTests (23): thirty squares on two sheets of fifteen and fifty tall pages on four of
  thirteen and twelve, each a run of the numbers; a small picture at twice its pixels; a strip
  whole in a tile of its shape; a cut edge fading and a whole one not; a tall picture made wide
  enough for its tile; seven pictures and three chat logs get the sheet. `ResultGrouping` is the
  app target's and has no unit test: its change was read through the served answers above.

## The page an answer is on, and a PDF page to look at (2026-12-07)

From a look at AgenticOCR (arXiv 2602.24134: retrieve pages, then a 4B or 8B vision model zooms into
each). The model is not for a Mac at 4 ms a search. Two things it pointed at were.

- A PDF PASSAGE NAMED THE WRONG ONE OF ITS PAGES. A ~1,800-character chunk of a deck or a report of
  charts is on two to twenty pages. The passage step tiled it across the page breaks and named the
  page its best window started on, which moved the top row a page back 29 times in 35 and was right
  no more often than the chunk's own locator. Now each page's share of the chunk is embedded, the
  closest to the query is the page, and the window is looked for on it (`PassageWindow.best`,
  `PassageRecovery.pagesOf`). The words shown start on the page named, as before. Served search,
  `search_inline`, REST and the window's rows, which share the step.
- MEASURED on MMLongBench-Doc (135 public PDFs, 6,522 pages, 845 questions with their pages labeled;
  Nano, `search_inline` in a known file). Tuned on 176 questions, read on the other 669 through both apps:

  | right page is | before | now | gained / lost |
  |---|---|---|---|
  | first | 44.2% | 47.7% | 30 / 7 (p = 0.0002) |
  | in the first 3 | 64.1% | 65.5% | 16 / 7 (p = 0.09) |
  | in the first 5 | 72.2% | 74.0% | 17 / 5 (p = 0.02) |

  The tuning questions had said 47% to 52%: the held-out ones are the number. The others there, right
  page first: the chunk's locator 43.9%, the page holding most of the window 45.0%, tiles cut at the
  breaks and pooled by page (nothing more embedded) 46.2%, PDFPagePick 47.2% with twice as many lost
  (39 / 19), the pages' whole text 47.4% at twice the characters.
- ONE PDF, OPENED ONCE. A passage's chunk was recovered from its own PDFDocument and its page found
  in another, so every page was read twice; PDFKit keeps the text of a page it has read. Both now read
  the held one, a lock a document (`PassageRecovery.reading`).
- WHAT IS HELD OPEN IS COUNTED IN PAGES (`heldPages`, 64 over at most four PDFs). PDFKit keeps 0.1 to
  1.5 MB of layout a page read; held by document alone, four annual reports were 226 MB, let go only
  when others took their place. At 64 pages the app ends 20-60 MB above the old one after 669 searches
  in 135 PDFs (one run of four 250, unexplained), not 120-220, and is as fast.
- WHAT IT COSTS, old and new turn about on a busy M3 Ultra, two rounds. Characters embedded a question
  2,039 -> 2,503. Through the app: `search_inline` file after file p50 70-72 -> 37-38 ms, p90 158-161
  -> 98-100; in mixed files p50 77-80 -> 74; `search` p50 46-47 -> 31 ms; 8 clients 175-176 ->
  174-176/s, 32 189-193 -> 192-207 (the last three before the page cap). Not timed on a small Mac,
  where the embedding is the larger part. At `max_snippet` 220, first: 45.3% -> 47.7%.
- A PAGE'S PICTURE THAT MATCHED KEEPS ITS PAGE (`pinned`): the words shown beside it are that page's,
  not the best of the chunk's.
- `read_file` WITH `region` SHOWS A PDF PAGE, whole ([0, 0, 1, 1]) or a part drawn at the size asked:
  a chart, a form, a scan. Their own Gemini-with-the-zoom-tool row nearly ties the trained 8B (65.7
  against 66.4, 76.5 against 78.6), and an agent is that model already. No model of Omni's runs; 30-55
  ms a call. Without `region` a PDF reads as it did. Drawn by PDFKit, turned and cropped as the page
  is shown: CGPDF leaves out what was typed into a form. What agents gain by it is not measured.
- NOT DONE: scans read in zoomed pieces at index time (97.5 -> 98.3% of words for 216 -> 1,032 ms a page).
- PassagePageTests, PDFPagePictureTests.

## Neural Engine mode audited again (2026-12-09)

Han: "make sure when ANE mode is selected everything that should be on ANE is in fact running
efficiently on ANE. And no back and forth unnecessary offload between cpu GPU and ANE".

WHERE EACH PROGRAM RUNS, op by op (MLComputePlan: each op's preferred device and cost, and every
change of device in op order). Text at every baked length (L32 ... L1344), the long-text layer and
every vision function (E, B, M at every size): all on the Neural Engine, no change of device inside a
program. Audio was not: its front end (F, the two strided convolutions before the blocks) ran wholly
on the CPU since the port. A convolution whose kernel is an input is refused by the Neural Engine
(the refusal the towers met at batch > 1, "all or nothing"), so every recording went CPU (front
end), Neural Engine (32 blocks), CPU (the projection, below), Neural Engine (backbone).

THE AUDIO FRONT END AS A MATMUL. Tools/ane/build_audio.py writes each convolution as its taps: the
input padded by one, three strided slices concatenated on channels, then the program's matmul with
the weight as an (out, 3 x in) matrix - which the checkpoint's [out, k, in] layout already is
(ANEAudioBackend.kernel). Now 100% on the Neural Engine in both models. Per call (anepar), old ->
new: F1 13.2 -> 1.4 ms, F2 13.7 -> 1.9, F4 14.2 -> 2.4, F8 16.9 -> 3.3, F16 22.4 -> 5.2, F32 30.9 ->
8.9. Against the GPU, the 11 recordings:

    measure                                     Nano old -> new          Small old -> new
    vector cosine (aneengine), min / median     0.98773 -> 0.99784 /     -
                                                0.99855 -> 0.99899
    tower tokens (aneaudiotokens), worst token  0.65942 -> 0.87900       0.71178 -> 0.88605
    tower tokens, median of clip medians        0.99969 -> 0.99988       0.99969 -> 0.99989

  Handed to the GPU: 0. ANEModeTests.testRecordingsOnTheNeuralEngineAtEveryChunkCount (1.5, 9 and
  45 s against the GPU); with the weight laid out (out, in, k) it fails at cosine 0.23-0.37.
  - The projection at one and two chunks (P1, P2) is placed on the CPU by Core ML (0.4-0.5 ms a
    call), P4 and up on the Neural Engine. MLComputeUnits has no Neural-Engine-only value to force
    it, and it is a whole program, not a hand-off inside one.

FIVE THINGS STILL RAN ON THE GPU IN THIS MODE, and no longer do:
  - THE TEXT PROGRAM'S WEIGHT FILE, written on the Mac at the start of the one-time build
    (ANEProgram.transformed), cast each tensor to fp32 with an MLX op - on the GPU, the default
    device: 75 ms of GPU at every new install. Read from the tensor's own memory now
    (ANEBlocks.floats, as the towers already did); ANEProgramTests check the file's SHA-256.
  - THE TAG PRIOR'S SEED (six neutral pictures through the image model, for a new index or label
    cache only) ran on the GPU's image tower while this mode's image functions were not in yet: 91
    ms of GPU in the first minutes. seedTaggerPrior returns false while images are deferred, and
    the app seeds at the media phase, before that phase's pass, so no picture is tagged against an
    unseeded prior. ANEModeTests.testTheTagPriorWaitsForTheNeuralEnginesImageModel; without the
    guard it seeds on the GPU and fails.
  - VISION'S TEXT READING (screenshots, and every page of a scanned PDF) converted each picture on
    the GPU before reading it, whatever unit the request runs on: 0.60-0.79 ms of GPU a read with
    the request held to the Neural Engine, the GPU or the CPU alike (VNRecognizeTextRequest has one
    stage, .main; the conversion is outside it). Handed a pixel buffer drawn on the CPU, Vision
    uses none: the same text (shotbench reader, the eval bed's nine screenshots and the test
    corpus's: 378 words and 74 of 76 known lines in both, whole and in pieces), but ~7% slower a
    screenshot, interleaved in one binary (in pieces 664 / 638 / 657 ms against 704 / 692 / 700),
    its conversion then on the CPU. A gray buffer was faster and changed the text of 2 of 18. On
    scanned pages the two read a little differently (Vision scales each its own way): on
    Tools/ocr/make_vision_pages.py's 24 pages of known text the same at their own size (character
    error 0.2543 both), at the 1,568 pixels the indexer draws a scan 0.2301 with the CGImage and
    0.2032 with the buffer (5 pages better, 4 worse, 14 the same). So only this mode hands Vision the buffer (ScreenText.lines, OmniCompute.offGPU); the GPU mode
    keeps the CGImage. In run2 below, Vision's queue was 211 of the 219 ms of GPU between the
    launch and the OCR (238 scanned pages and 12 screenshots); this Mac has ~1,760 scanned pages. ScreenTextTests
    .testNeuralEngineModeReadsAScreenshotWithoutTheGPU, its GPU-mode read the positive control;
    with the CGImage it fails at 4.1 ms.
  - THE TEXT WARM-UP AFTER AN ENGINE RELOAD (a tower switched, a model changed) warmed the GPU's
    text kernels whatever the mode. warmText skips itself in this mode now (the launch's call was
    already skipped). ANEModeTests.testTheTextWarmUpLeavesTheGPUAloneInNeuralEngineMode, the GPU
    mode's warm-up as the positive control (10.9 ms when the guard is taken out).
  - THE STAMP'S PROBE A SECOND TIME. The engine keeps the probe's vector (and the queries') per text
    encoder; the media phase's release of the GPU towers built the text encoder again from the same
    text tensors through the setter that drops them, so the next pass embedded the probe on the GPU
    again: 6.3 ms in run3 at the end of the first pass. The release keeps them now (the same
    tensors, the same vectors). ANEModeTests.testNeuralEngineModeReleasesTheGPUTowersAndKeepsTheSpace
    checks the encoder generation and the probe across the release; through the setter it fails.

WHAT A LAUNCH STILL SPENDS (omni-verify anegpu: the app's launch steps in its order, this process's
own GPU time after each): the engine's load 23.5 ms for the text backbone and ~4.4 more for the
towers (a text-only engine, then the app's), the stamp's probe 5.5 ms, the media phase's install
0.9 ms (the vision tower's position table and a text encoder without the towers); the warm-ups,
the phases, a query, passages, a picture and a recording 0. The load is shared with the GPU mode
and once a launch; loading on the CPU's stream would move it at a cost to launch time not measured
on a small Mac, so it stays. In the app a relaunch measured 33-44 ms in all.

WHAT STAYS OFF THE NEURAL ENGINE, on purpose:
  - OCR (jina-ocr-v1) on the GPU: a decoder with a KV cache, started by the user, indexing stands
    down for it.
  - The stamp's probe: one text forward a launch on the GPU. The stored vector was written by the
    GPU path, and a Neural Engine probe (cosine ~0.999 to it) would read as weights that moved.
  - Tag scores on the CPU (an image's rows against the 25,465 labels: 5.5-13.1 ms, 2% of a phone
    photo's time, 14% of a 512 px picture's): a lookup against a stored matrix, like the store's
    scans, which this mode keeps on the CPU. A program for it was not built.
  - Video frames and image decoding: AVAssetImageGenerator and ImageIO's thumbnails, 0 ms of GPU
    (omni-verify anegpufiles: each framework call the indexer makes, one file at a time).
  - The window's own drawing.

GPU TIME PER PHASE in the app, an isolated instance in this mode from an empty index (the test
corpus; the UI script, 40 s of REST/MCP/CLI, 60 s of served tools including read_file with region,
clipboard, files added, one OCR; gpuq.py per queue). run1: the build before these changes; run2:
the weight file, the seed and the audio front end; run3: and Vision; run4: all five. run1 and run2
start from an empty program cache (the one-time build), run3 and run4 from a built one.

    phase                                  run1             run2              run3     run4
    launch to text ready                   167.1 ms         38.9 ms           33.4 ms  37.3 ms
      (run1: to images ready)
    text ready to images ready             (above)          1.0 ms            5.4 ms   4.6 ms
    images, recordings, video indexed      -                217 ms (Vision)   6.3 ms   0 ms
                                                                              (probe)
    idle, UI, served load and tools,       0-25 ms          0.7 ms            1.2 ms   1.6 ms
      clipboard                            (drawing)        (drawing)
    files added and indexed                0 ms             0 ms              0 ms     0 ms
    OCR, two pages, and 10 s after         1,259 ms         2,051 ms          2,068 ms 2,048 ms

  What is left after the launch is the window's drawing and the OCR (by design). A relaunch of
  run4's index for 5 minutes, the enrichment reading the long scans' pages with Vision meanwhile
  (207 and 41 text pieces; 208 and 41 from the CGImage in run2): 33.3 ms, all at the launch.
  Served tools: no failure but read_file asked for a scanned PDF's text (the answer points to ocr
  and to page with region); region on PDF pages answered every time.

A LONG SCAN CUT SHORT STAYED SHORT, found in run4 and fixed. run4 was the only run of four whose
pass was cancelled (the clipboard phase's capture, as the served tools ended), and its 196-page
scan kept pages 1-122 with no cursor (no streams.json); the next pass and a relaunch both counted
it unchanged. 122 is a turn's end: Nano at the default headroom has a 4 GB budget, so a group of 2
pages, then 40 a turn (2, 42, 82, 122). The cancel did its part (the fifth turn failed and stored
nothing, the cursor at 122); the next pass lost it. In the text phase the scan waits for the image
phase (deferredKinds): consumed with nothing stored and no cursor yet, so the pipeline recorded its
content key and its enrichment ledger entry anyway. The pass after the cancel then found that key
in decode, and content dedup handed the scan its own first 122 pages as a copy of itself
(duplicateChunks takes a file's own rows, for a touched file); a duplicate takes no turns, so
settleCursor finished the cursor. Now an item left for a later phase (`waitsForPhase`, set where
the pass and the watcher's path return it) records no key, no ledger entry and settles no cursor:
nothing of it was stored. MediaTurnTests.testADeferredScanCutShortIsResumedNotTakenAsItsOwnCopy
(deferred, then cut inside its second turn, then a pass): before, the key was there after the
deferred pass and the scan ended at its first turn, 8 of 45 pages; now all 45. Only Neural Engine
mode defers kinds, so only it could hit this: its text phase, then a pass cut short in a long scan.

ALSO FOUND: Tools/ane/powerlog reads only the GPU on Darwin 27.2 (CPU, Neural Engine and DRAM 0 J
through a 28 s run that kept a core busy), so energy was not measured here. The Neural Engine's
compiled cache follows the client binary as well as the path: every rebuilt omni-verify compiled
all of Nano again (615 s), while the app's relaunches loaded in seconds.

## FlashRetrieve's block bounds, measured on our vectors and not done (2026-12-10)

From a look at FlashRetrieve (arXiv 2612.04332; retrieval.blog/flash-retr): exact top-k over SPARSE
vectors (BM25, SPLADE) on a datacenter GPU. Per 64-document block an upper bound, blocks scored
highest bound first, the rest skipped once no bound beats the k-th best score: 56 us on 134M passages.

- NOTHING SPARSE TO TAKE IT TO. Ranking is dense. SPLADE is a model we do not ship. A lexical index
  over chunk text was measured and not built (LexicalIndex: chunk text is not stored, 0.75 GB against
  2.41 MB for names). The two lexical channels there are (names, identifiers) are FTS5 sidecars at
  ~1 ms a lookup, a scale where a GPU engine has nothing to win.
- THE BOUNDS DO NOT CARRY OVER TO DENSE VECTORS. `Tools/eval/blockbound.py` on the bench index's
  own rows (Nano, 768 dims): ten slices of 99,968 rows spread over its 9,984,194 (storage order kept
  within a slice), 200 other rows of it as queries. A row as the query is find-similar, the
  optimistic case: its k-th best is 0.84-0.87 (median), a bar a typed query does not set, so a
  typed query skips less. Rows that must still be scored, median (p90) over queries:

      bound                                                        k = 10         k = 120
      box (each dimension's max/min), 64 rows in storage order      84.8% (91.2)   85.2% (91.2)
      box, 64-row blocks of rows sorted by k-means (4,096)           61.5% (68.9)   63.5% (72.3)
      ball (q.mu + |q| r) per k-means cluster, 4,096 (~207 rows)     61.2% (74.9)   65.0% (78.7)
      ball, 16,384 clusters (~49 rows)                               43.5% (63.0)   48.4% (66.9)

  A 768-dimensional unit vector spreads over every dimension, so a block's max and min leave its
  bound above most k-th bests (median bound 1.48 in storage order). And the bytes lose to the
  one-bit scan, which reads 96 B a row: a box bound alone is 48 B a row of metadata, and scoring
  even 43.5% of the rows in bf16 is 668 B a row, 7x the scan. Clustering also means a row order other
  than slots: a migration. One contiguous slice of 1M rows read 33.5% instead, 46% of it a single
  cluster of 461,671 near-identical rows: a slice is not the index.
- WHERE A SEARCH'S TIME GOES ANYWAY: the one-bit scan is 1.0 ms of ~5 at 946k rows on the CPU
  ("Search on the CPU, faster"), and coarse 15 ms of 30 (repeated) or 67 (new) at 9.5M rows; a
  served search is ~9 ms, 31-38 with passages, and serving runs at 480-550 searches/s.

## PhaseGate, read against our numbers and not done (2026-12-11)

A poster at the NeurIPS 2026 Workshop on On-Device Intelligence (KAIST): on unified memory a CPU
retrieval queue (FAISS HNSW, 100K x 384) beside an MLX-LM decoder (Qwen2.5-1.5B 4-bit) raised the
decoder's p95 time per output token 60-61% with four workers, its prefill 5.7-6.9%. PhaseGate admits
four retrieval calls during prefill and one during decode: 2.0x retrieval throughput on a base M4
Mini within a 25% decode budget (M2 1.8x, M2 Pro 2.5x).

- ITS PRECONDITIONS ARE NOT OURS. It needs a decode phase in the same scheduler and a backlogged
  retrieval queue that can wait for prefill. Embedding is prefill only. Our one decoder, OCR, already
  has the arbitration: an OCR run stands indexing down, a search goes between its steps
  (`GPUInteractive`: a search during OCR p50 18.1 ms against 17.8 idle, OCR 505 -> 495 tok/s; ocr.md),
  and its decode step is not bandwidth-bound here (177 of ~800 GB/s; ocr.md). Our searches are
  interactive, 5-38 ms each: holding one for a prefill window is latency the user waits through.
- AN AGENT'S LLM IN ANOTHER PROCESS shows us no phase, and a tool call does not overlap the decode
  that asked for it: the model waits for the answer.
- WHAT IT DOES RAISE, NOT MEASURED: Omni's indexing beside a local LLM's decode. Neural Engine mode
  cost a compute-bound GPU app 0.7% (gpuhog, "The Neural Engine, measured again from scratch"), but decode is the
  bandwidth-bound case this poster shows is sensitive, and on a base Mac (~120 GB/s against ~800
  here). Needs a small Mac: an MLX-LM decode's tokens/s alone, beside indexing on the GPU, beside
  indexing on the Neural Engine.

## The memory a collection kept, and the watcher batch that never finished (2026-12-12)

Han's Omni at 10.7 GB and growing, no changed file indexed for nine days. Nothing was lost to a
leak; four things fed each other. Read off the live process (`heap`, `vmmap`), never touched:

| what | size | in use |
|---|---|---|
| the row table (`[Row]`, 24 B a row) | 7.39 GB | 8.77M rows in room for 308M |
| `fileID`, `occSlot`, `kindCode` | 2.8 GB | the same |
| `deadRows` (2^28 buckets) | 1.1 GB | once over 100M dead rows |
| ~2.5M path strings and loop temporaries | ~0.6 GB, growing | the stuck watcher batch |

- THE TABLES KEPT THEIR PEAK. A collection dropped the dead rows with `removeLast` and
  `removeAll(keepingCapacity: true)`, both of which keep the buffer. After the compaction and the
  tail reclaim's in-place pass, `fitRowTablesLocked` copies a table into a fresh array once its
  capacity passes twice its count plus 4,096 (which geometric growth alone never leaves, so an
  ordinary collection copies nothing) and lets the dead set go; the collection ahead of a stamp
  (below) builds its tables at their size. CollectionMemoryTests: the slack per table and the dead
  set after each kind of collection, failing with the fit taken out. `residentSearchMemory()`
  reports the dead set (`dead-set`).
- COLLECTED UNDER COVERAGE, OFF THE QUEUE, WITH NOBODY IDLE. Under coverage the only collection
  was the tail reclaim's before its cut, which waits 30 s with no write and a minute with no
  search: never, on a Mac with agents and logs. And the row sidecar carries tombstones (record byte
  49), so each open loaded them again: the bench index, settled, opens with 3,770,396 of 13.5M rows
  dead and kept them all session. First written as an in-place pass inside the stamp's hold; on a
  settled bench clone (`mutbench --crud delpaths 150000 1000`, OMNI_SEARCH_TIMING=1, old and new
  interleaved twice) it held the queue 352-447 ms, the same at 0.53M dead as at 3.77M (one pass
  over every row, the copies, the file windows), and the worst search went 256/285 -> 495/461 ms.
  Not shipped. Now `collectTombstonesAhead`, at the head of a stamp under its write gate (beside
  flushVectorsAhead): a copy-on-write snapshot of the four tables, then off the queue the live rows
  copied run by run, the file windows, the folded prefix's occurrence count and the CSR, and a hold
  that only swaps them in. The swap is refused when anything changed meanwhile: while the snapshot
  holds a table, any write to it moves it to a new buffer, so the same buffer is the same contents
  (the dead set by its version, file and slot counts by value); the gate is not relied on. Same
  runs: built in 84-103 ms off the queue, swapped in 0.0 ms, worst search 317 ms against 329/296
  (one 996 ms search in the other new run was a snippet read behind a 1.1 s checkpoint restart, 14 s
  in, nowhere near either collection). The first search after an open went 143 -> 80 ms: it no
  longer rebuilds the CSR over 13.5M rows on the queue (61 ms). `MUT_DEAD_BUDGET=<n>` sets the
  budget for a bench run. CollectionMemoryTests: a stamp collects with nobody idle and the tables
  shrink; a table written mid-build (no gate) is not swapped in, nothing lost, the next one
  collects. The row-window audit (OMNI_ROW_WINDOW_VERIFY=1) passes over the swapped tables.
- WHAT FILLED THEM: RE-READS STARTED OVER. On 2026-12-02/03 the index wrote ~142M rows in 17 h, of
  files last changed in 2025. `rereads_owed` held `.openclaw` and a backup Downloads, so every pass
  read their long text and documents again (Rereads, past the mtime check), and only a whole pass
  ends the rules (stampRereads). File events paused the pass every ~30 s (the event wait limit),
  and each restart read the same files from the first. Now the Indexer keeps when it began reading
  under the rules as they stand (`rereadCampaign`: the rules as stamped, not as readable now), and
  a file whose rows it wrote since (`files.indexed_at`, `VectorStore.lastWritten`) is passed over.
  Sound because a content key carries the read rules (`|x1`, the whole-file digest of a streamed
  text): a dedup copy or a rename can only reuse rows written under them. In memory on purpose: a
  persisted start would let rows another build wrote meanwhile (a downgrade and back) pass for
  read. A relaunch reads the owed files once more. IndexerStateTests
  testARestartedRepairPassesOverWhatItWroteAlready.
- THE WATCHER BATCH THAT NEVER FINISHED. A drain that waits past the limit is cancelled, and the
  cancelled batch went back to the queue whole, gone paths included, with what arrived meanwhile.
  ~2.5M gone browser-cache paths (`Cache_Data`) took 2-3 min to classify (an NSString ancestor walk,
  68-80 us a path, 46-66 on bridged strings, autoreleasing NSPathStore2 with no pool), so every
  attempt was cancelled before it reached a file. Now:
  - `Indexer.vanishedTopmost`: one pass over each path's UTF-8 with a rolling FNV-1a, checked at
    each `/` against the absorbing paths' hashes and confirmed by the string set; the roots'
    ancestry as one Set instead of a `p + "/"` per path; storedFiles a slice of 4,096 at a time;
    `foldersWithRows` 512 folders a hold, a directory probe ahead of the rows query.
  - `updateOutcome(...).settledGone`: what a cancelled batch did delete, and gone paths with nothing
    left, are not queued again (AppModel's two re-queues).
  - FSWatcher's paths native, its queue `autoreleaseFrequency: .workItem`.
  `omni-verify gonebench <clone> <roots> [n] [bridged]` (a probe read every 10 ms beside it), 2.5M
  gone paths on a bench clone: removeVanished 18.71 s (7.49 us a path, worst probe wait 2.3 ms),
  update 22.38 s (8.95 us, worst 20.6 ms), against 68-80 us a path before (about 3 min). access(2)
  alone is 2.64 us a path on that volume. WatcherBacklogTests: the cancelled batch's settled set,
  the topmost pass against the old walk over 40 random rounds.
- THE CHURN SOAK, OLD AND NEW BUILDS, two pairs of 20 min (Tools/agenteval/drain-soak.sh, which
  now prints each sentinel's latency and counts the sentinels still waiting when it stops; before,
  those were neither a latency nor a stall). No stall in any run; worst latency 205 / 139 s new,
  208 / 235 s old; served searches at the same median once past the first passes (16-20 ms), with
  Han's own Omni at 97-190% CPU beside them (an earlier pair's 48 against 20 ms did not repeat). No
  collection ran in either (none logged with OMNI_SEARCH_TIMING=1). BOTH BUILDS drain late in
  the run only every ~200 s, the bursts landing two or three at a time (5,190 and 7,791 events in
  one update), with no pass logged then; 0.18's soak had a worst latency of 61-93 s. What held them
  back was the main thread, busy for good with the sidebar's History as the soak's searches filled
  today's folder, the watcher's hop to the main actor waiting behind it: ui.md, "The History an
  agent filled in a day" (2026-12-13), with the soak before and after.

## The link that led out of the folder, and the invariants proved (2026-12-14)

Issue #34, a review of 540548b..9de1922, and the invariants the code rests on and never states,
each proved in Lean or given a counterexample. `Proofs/` holds the proofs (below).

THE LINK (issue #34). A symlink inside an indexed folder, made while the app runs: the watcher's
batch asked `stat`, which answers for the target, so the linked folder was walked under the link's
path and everything in it became searchable and served. A full pass never did this (the walk reads
entries without following them). Worse than the report: the rows stayed after the link was removed
and after a relaunch, because no pass looks outside its own folders.
- `Indexer.update` asks `lstat`. A link below the folder, or a path through one, is out, and rows
  under it go. A folder the user added that is itself a link is still indexed. `file_status` says
  "it is a symbolic link" and names no queue.
- ROWS ALREADY IN. The open path asks for rows outside every folder the index is for
  (`VectorStore.strays`, `AppModel.sweepStrays`) and removes them: no prompt, nothing by hand. The
  scan reads the directory table and skips a tree at a time (`StrayScan`): `mutbench --crud strays`
  on the bench clone 0.16 ms median, 34 ms the first after a cold open. It found 18 files
  there from a folder that was never a source.
- The first version of that scan resumed past `at0` from the folder's own row and passed over
  "at-2" and "at (old)", which sort between `at` and `at/` (`v1_misses`). The rule is proved
  (`scan_safe`, `scan_complete`), and the Swift answers the same 37,555 cases as the proved
  definition (Proofs/Fixtures/StrayVerdicts.lean, SymlinkScopeTests.testVerdictsAreTheProvedOnes).
- `Tools/agenteval/symlink-probe.sh <app> <new scratch>` is the issue through a real instance; with
  `SEED=1` an older build leaves the rows first. The build before: found at every step. Now: 0.

WHAT THE REVIEW FIXED, each with a test that fails without it unless it says otherwise.
- Crashes: a served `since` or `until` past what an Int holds (`Int(_:)` traps in the compact scan's
  mask, so on a large index one REST request with `"since": 1e19` ended the app; shown on an isolated
  instance with OMNI_QUANT_BASE=1, where a small index's exact scan never gets there); a linked Mac's date of that kind (ServedClock); a PDF with fewer pages than when it
  was indexed (PDFPagePick, a range with its ends crossed); a window title over 65,535 bytes
  (ScreenHistory); the folder map's walk when a collection moved rows between two slices.
- Rows lost or kept: a file under a folder that could not be read (permission, a volume not
  answering) lost its rows, since any failed stat counted as gone: only ENOENT and ENOTDIR do now
  (`Indexer.saysGone`). A folder that took a file's name left its own files' rows behind when it
  went. A folder delete tombstoned a file at the folder's own path in memory and kept it in SQLite.
  A folder and a link to it, both added, were walked twice. A long text stored a window at a time
  kept date 0 in memory, so a date filter dropped it.
- Screenshots: a deleted shot's exported copy stayed in the temporary folder, and its app and title in
  the catalog; two shots of the hour the clocks go back had one path; a link stopped resolving when
  another display's frame of that second was flagged later; a display that went away kept its
  encoder; N deletes were N rewrites of a segment (one per segment now); the confirmation ran its
  loop inside a main-queue job, so nothing on the main actor ran while it was up. Asked for through
  an isolated instance from a result and from the timeline (perf steps `shotdeleteresult:ask`,
  `shotdeleteask:<scope>`, answered by `promptanswer:<button>|<s>`): Cancel keeps the shot, Delete
  takes that one, 20 of 20 main-queue jobs run behind it. An isolated run's pictures for a drag
  are beside its own index (`AppModel.shotDragDirectory`): they go with its shots, and the temporary
  folder is the user's Omni's too.
- What a search or a read says: characters in no window of a passage (`PassageWindow.tiles`); the
  columns past a wide sheet's first 225 characters found by nothing; "Line N" of a file over 2 MB
  counted at line feeds only, where the index counts every line break; a page read said cut when it
  was not; `sort: date` over a listing stopped at 30; `more: true` on the last page a tool accepts.
- The app, each on an isolated instance, the build before against this one: a file saved on battery
  waited for the charger when the hold had stopped a pass, and did not when it began idle; a paused
  folder whose parent was added had its changes dropped by the watcher and taken by a pass; a folder
  renamed and then removed while indexing was paused came back, searchable and under no source. By
  reading, not reproduced: "Remove from History" on a day used the range of the last draw;
  a region of a Photos picture counted in the capped rendering's pixels; a re-read cursor past the
  end of its plan.
- Speed: the watcher queue's filter on the main thread, 200,000 paths and five folders, 783 -> 12 ms
  (the folders' paths spelled once); a read of several PDF pages opens the file once (six real PDFs:
  148/86, 157/121, 65/47, 28/21, 25/14, 86/48 ms). The line scan of a large text: counting every
  line break byte by byte was 104 ms over 100 MB against 13 for line feeds alone; eight bytes at a
  time it is 16 ms (Chinese) to 57 (English with three curly quotes in ten words).
- The watcher's gone paths with all of this in (`gonebench`, 600,000 paths, three interleaved pairs,
  medians): update 7.87 -> 8.01 us a path, removeVanished 6.74 -> 7.26, the pairs overlapping.

THE PROOFS (`Proofs/`, Lean 4.36, no Mathlib; `cd Proofs && lake build`, 90 s; 352 theorems, no
`sorry`, no axiom of ours, no `native_decide`). Each file's head says what is proved, what was
refuted and by which input, and how the model maps to the Swift, abstractions included. A proof is
about the model: each was read against the Swift, and only StrayScan is tied to it by a test.

| file | the invariant | outcome |
|---|---|---|
| StrayScan | the scan removes exactly what is outside | proved; the first version refuted |
| FolderDelete | memory and SQLite drop the same files | refuted (a file at the folder's path), fixed, proved |
| Vanished | nothing is left under a gone path | refuted (a folder that took a file's name), fixed, proved |
| SlotAllocator | a position is never handed out twice | needed the caller's care; with the guard, proved for any calls |
| TailPlan | the tail cut removes holes only | proved |
| RootScope | a path is under at most one root | proved; the walk's list refuted (a folder and its link), fixed |
| Walker | the pool ends only when nothing is left | proved (not termination) |
| RunState | one index run at a time; nothing deferred is lost | refuted three ways, fixed by two guards, proved for any trace |
| LinkChannel | each call is answered exactly once | proved |
| Tiles | every character of a part is in a window | refuted, fixed, proved |
| PagePack, PagePick, PageOf | pages within the cap; the page opened exists; the page of a chunk | two refuted and fixed; proved |
| GridChunk, SheetRows | every character, every row, in a piece | proved; a negative overlap loses text (no caller sets one) |
| Paging | `more` names an offset that is accepted | refuted, fixed, proved |
| HistoryDays | the sidebar's days partition the history | proved, for any order |
| Gear | a cut can land on any character | REFUTED AND LEFT: see below |

- RUNSTATE is the one no test reached: each trace needs a folder's delete to end inside a pass. A
  second removal's rows taken while the pass storing them ran (`ce1`), a restart spent on a pass
  already running (`ce2`), two passes on one Indexer after Pause and Resume (`ce3`). The guards are in
  `drainDeferredAfterPass` and `restartOrPark`; `drain_guard_needed` and `park_guard_needed` say why
  both. Change either function and run the model with it.
- THE CHUNKER'S HASH CANNOT CUT AT EVERY CHARACTER (Gear). Bit 0 of the rolling hash is bit 0 of the
  byte's table value and both masks test it, so a byte with an odd value never carries a cut: 133 of
  256, the line feed among them, and the lead bytes of Thai, kana, Hangul and much of Chinese. Such
  text gets its cuts from the other bytes in it, or at the length limit. On real articles (Wikipedia,
  5 a language, 4 English) cuts at the limit were 25 of 68 in Thai, 9 of 58 Korean, 5 of 54
  Japanese, none of 51 Chinese or 113 English; and one line put in near the start made 7 chunks of 73
  new in Thai, 8 of 63 Korean, 6 of 59 Japanese, 5 of 56 Chinese, 4 of 117 English: 1.0 to 1.6 an
  article, so the cuts fall back into step. LEFT: another hash is another key for every chunk, a full
  re-embed of every index for that.

FOUND AND LEFT. Fourteen `exec("COMMIT;")` in VectorStore do not look at the answer, and memory has
moved by then; a full disk there leaves the two apart until a relaunch (the tail reclaim uses
`execChecked`; there is no way to inject the failure yet). Sheets and thumbnails are drawn on the
concurrency pool after `ServedWork.run` returns; moving them in caps pictures at four at a time, which
needs the load eval. The top-k reducers are sized by distinct paths: only a path table that
repeats one would overrun, and nothing shipped writes one.

## v5.1, and the upgrade from v5 (2026-12-21)

jina-embeddings-v5.1-omni (Nano and Small, the `-retrieval-mlx` repositories) came out with better
pictures, video and audio and, by Jina's account, the same text space. Only v5.1 is downloaded: Nano
by default, Small if chosen on the first-run screen or in Settings > Storage > Model. An install on v5
keeps it until "Upgrade to v5.1..." there (a confirmation, then the download beside the old model, the
switch, and the old folder removed once the new model is loaded).

THE WEIGHTS. Same tensors, names and shapes as v5. The text tower is v5's to the last bit or so
(last-place differences); what changed is the vision tower, the merger, the audio projector, the
media boundary tokens' embedding rows, and Small's audio tower. The MLX repositories have the
retrieval adapter merged already. Ours: release `embed-weights-v5.1`, written by `exportmerged` as
v5's was, with `omni_model` in config.json naming the model (`EmbeddingModel.read`; the HF config is
read when it is not there). The vision tower and merger stay fp16 as published; the backbone bf16.
- Text against v5's fixtures: worst cosine 0.9999, token ids all exact: the same space, so an index
  built with v5 keeps every text row.
- Media against the official PyTorch model in fp32 (`Tools/gen_torch_fixtures.py`, `omni-verify
  mediaparity`), our fp16 / fp32 tower: Nano image 0.99991 / 0.99986, video 0.99996 / 0.99994,
  audio 0.99996; Small image 0.99974 / 0.99969, video 0.99937 / 0.99979, audio 0.99990.
- TRAP: the oracle was bf16 without saying so. Small's config pins its vision tower to bf16, and
  `from_pretrained(dtype=torch.float32)` leaves it there; our patch embedding matched a float64
  computation to 2e-6 while torch's was off by 0.026, and Small's image parity read 0.9975. The
  fixture script now calls `.float()` on the loaded model.

SEARCH QUALITY (`omni-verify eval`, 155 queries, eval-bed-2, fresh indexes; R@1 / MRR):

    tag (n)            Nano v5        Nano v5.1      Small v5       Small v5.1
    audio (9)          0.67 / 0.794   0.67 / 0.781   0.56 / 0.659   0.78 / 0.847
    doc (23)           0.87 / 0.918   0.91 / 0.949   0.83 / 0.896   0.91 / 0.943
    image (13)         0.69 / 0.770   0.77 / 0.885   0.85 / 0.910   1.00 / 1.000
    image-ml (10)      0.40 / 0.619   0.50 / 0.677   0.60 / 0.728   0.80 / 0.834
    kind (7)           0.71 / 0.857   0.86 / 0.929   0.71 / 0.857   0.86 / 0.929
    kind-x (6)         0.83 / 0.917   1.00 / 1.000   0.83 / 0.917   1.00 / 1.000
    deck-pic (3)       1.00 / 1.000   1.00 / 1.000   1.00 / 1.000   0.67 / 0.681
    pdf-figure (3)     1.00 / 1.000   0.67 / 0.833   1.00 / 1.000   1.00 / 1.000
    video-moment (2)   0.50 / 0.500   0.50 / 0.750   1.00 / 1.000   0.50 / 0.750
    ALL (155)          0.85 / 0.896   0.86 / 0.914   0.87 / 0.917   0.92 / 0.947

  Tags not listed are equal or within one query. Answers folded under "weaker matches": Nano 2,
  Small 2, none of them in the top 10. Query by query, v5 -> v5.1: Nano 16 better, 8 worse (5 of
  them by one place; "chess rating of Lena Hofmann" finds the right workbook at another sheet
  place); Small 14 better, 6 worse (4 by one place). The two that fell far are Small's: "해바라기"
  (sunflower) 36 -> 104, and "an archery target" (a slide's picture) 1 -> 24 behind bowling, hockey
  and billiards photos - the model's: a slide picture and a photo get the same lift, so no scale
  moves one past the other.

THE LIFT (VectorStore.mediaScale). v5.1 closed most of the modality gap for pictures, not for speech.
`gapdump` on the same 2,000 COCO images and captions (seed 42), a caption's own image against its
sibling captions: v5 Nano 0.426 / 0.650 = 0.655 (the 0.66 shipped), v5.1 Nano 0.577 / 0.650 = 0.887;
v5 Small 0.482 / 0.628 = 0.768, v5.1 Small 0.588 / 0.628 = 0.937. Speech (`omni-verify audiogap`: the
bed's nine spoken queries, a recording against its own transcript as a document; ratio of medians,
median ratio): v5 Nano 0.490 / 0.543, v5.1 Nano 0.473 / 0.467, v5 Small 0.515 / 0.585, v5.1 Small
0.554 / 0.602. Three arms on the eval, ALL MRR Nano / Small:

    v5's scale for every kind (0.66 / 0.77)             0.899 / 0.937
    v5.1's picture ratio for every kind (0.89 / 0.94)   0.899 / 0.939   audio 0.417 / 0.606
    pictures, scans and video 0.89 / 0.94, audio v5's   0.914 / 0.947   SHIPPED

  So a recording keeps v5's scale (`kindScale`), and the scale follows the model that wrote the rows
  (`VectorStore.mediaGeneration`, set where the indexer is made). Not measured: the audio ratio on
  its own (nine queries do not fix a ratio); the fold's 0.6 stays.
- Pictures stacked as near-identical (ResultGrouping, cosine 0.98; `picturevecs` on the bed's 46
  pictures with q80, q40 and half-size copies), Nano v5 -> v5.1: q80 copies 35 -> 36 stack, q40 16
  -> 11, half 12 -> 10, different pictures over 0.98: 0 of 1,035 both (max 0.860 -> 0.840). The
  threshold stays.

THE UPGRADE, as the index sees it. The stamp holds no model identity (width and version), and the
same-space probe is text (cosine >= 0.999 between v5 and v5.1), so the index is adopted as it is and
every text row stays. Media rows are another space and are made again, through the pipeline that
made them, with dedup on:
- The model's generation is in every media key: a picture's, a recording's, a video's, a scan's
  page pictures, a slide's picture, a Photos asset, a screenshot (`ModelGeneration.mediaKeyMark`,
  empty for v5 so no v5 key moved). A file re-read under v5.1 finds no v5 vector to reuse, and two
  copies of a picture under v5.1 share one vector as before. Text keys are unchanged: a document's
  words are reused, not embedded again.
- Which files: `Rereads.media` (the stamp `media_generation` is not the model's) and a campaign start
  stored once (`media_campaign`); a pass re-reads a file that may hold media (by kind, by extension,
  Photos, screenshots) and holds a media row written before the start (`VectorStore.holdsMedia`, one
  look per file, kept for the pass). Enrichment and the stored-extras re-tag skip such a file until
  it is read again. An empty index stamps at once.
- Done when: a pass that ended with no failure and deferred no media kind (Neural Engine mode's
  phases) stamps `media_generation`; until then every launch's pass carries on where the last
  stopped. A quit, a kill or a crash in the middle leaves the files already read at the new start
  time and the rest still before it.
- The lift follows the loaded model from the start (rows carry no generation): a picture not yet
  read again is v5's vector under v5.1's smaller lift, so it ranks lower than it will until it is
  read. The other choice, v5's lift until the stamp, lifts every picture already read too much
  (0.89 / 0.66 = 1.35x on Nano, 1.22x on Small), and pictures crowding the text out of a search is
  the worse of the two.
- A kind switched off with its files kept in the index is read by no pass, and switched back on its
  files would be unchanged: the stamp waits while such a kind holds files (Text for scan pages).
- The old models' folders go once Omni's own v5.1 has loaded, and only Omni's own v5 folders
  (Application Support/Omni/nano and small): read off the folders at every launch, not remembered, so a
  quit between the download and the load leaves nothing behind. The other size of v5.1 stays, to switch
  back to without a download. A download that fails
  leaves the old model in use. The upgrade never takes a copy in a Hugging Face cache.
- `ModelLocator.resolve()` takes Omni's own downloads before any Hugging Face cache: a cache holding
  v5.1 must not move a v5 install onto it unasked.

THE UPGRADE RUN THROUGH THE APP, AND KILLED (`Tools/agenteval/upgrade-probe.sh`: v5 index by the app,
cloned, finished under v5.1 once undisturbed with a search every 200 ms and once SIGKILLed at 3, 6 and
10 s; 1,239 files, 1,069 of them media). Undisturbed 37.3 s, the 170 text files passed over, no text
embedded; searches meanwhile p50 / p90 / max 52 / 78 / 283 ms (n=152). Killed: 1,069 -> 876 -> 709
files still owed at each kill, then a 24.3 s pass over those 709. Both: 0 failing checks, the same rows
per file and kind as the v5 index, no media row still v5's, every text answer the v5 index's own. The
two arms' digests differ and must: a kill regroups what is embedded together, and a vector regrouped is
~0.99994 to itself (`omni-verify vecdiff`: worst 0.99991 over 4,384 rows; shared results' scores within
0.001, three swaps at the end of a top 10). A probe that wants equality compares rows, not digests.
v5 itself is untouched on the 9.7M-row bench index: digest 134b9ff183fd2f29, p50 4.0-4.1 ms; v5.1 on
the same index 09a48eb25f3f752d (its lift), 4.0-4.1 ms. The kill found three faults, none of them new:
- A CONTENT KEY WAS RECORDED BEFORE THE ROWS IT NAMES. The pipeline recorded an item's key as it was
  consumed, while pictures, clips, text and duplicates wait for a batched write; the argument was that
  a key without rows fails duplicateChunks' check of the file's date. An UNCHANGED file read again under
  a new key (a generation, a picture size) still has its old rows, at that same date: killed between
  the two, the next pass found the new key naming the v5 rows and copied them over themselves. 14 of 46
  photos stayed v5's under a v5.1 stamp, with every check passing. `KeyLanding`: the key is owed at
  decode and recorded when the write lands, with the ledger's entry; a long file read in turns records
  its own at its last window (`recordWholeFile`).
- THE SCREEN-TEXT LANE'S WORK WAS IN MEMORY ONLY. A screenshot is stored, then its text read on a lane:
  killed in between, it kept a picture and no text for good (9 files). `lane_owed` is set in the
  enrichment ledger before the first job and cleared when the lane is empty; an open that finds it set
  runs the enrichment again.
- A NUMBERS DOCUMENT HOLDS PICTURES TOO (its words are read off Quick Look's drawing of it, which is
  embedded): it was not among `picturedExtensions`, so its key had no generation and the campaign
  passed it over.

THE OTHER SIZE (Han, 2026-12-21: "small is much better", so both are offered). Nano and Small are
different widths: the index is made again from nothing, by the launch pass that finds it obsolete.
Switched through the picker on 239 files: v5 Nano -> v5.1 Small 86.5 s, back to Nano 26.7 s, and Small
chosen again 12 s into Nano's pass; 0 failing checks each time. That last one found another fault that
was already there:
- A LONG FILE'S PLACE OUTLIVED ITS ROWS. The cursor of a file read in turns is kept beside the index
  (streams.json), and wiping the index left it: the next pass went on from the middle, and a log kept
  893 of its 1,953 rows for good, under its real date (before, a pause and then a switch did it). The
  same cursor took a recording part-read under v5 into v5.1 with its first turns' vectors v5's, dated
  after the campaign began. `Indexer.resumePoint`: a place is resumed only while the rows before it are
  in the index and not owed a re-read; else the file starts over.

THE DOWNLOAD (`ReleaseDownloader`, under all three models'). The embedding model had its own copy of
the transport, which began a part (up to 1.9 GB) again when the connection dropped; the other two went
on from a drop but not from a Cancel, a quit or a crash, since URLSession's resume data lives in the
process. One transport now: a data task writes to `<file>.partial` beside the file, each request asks for
the rest (Range, If-Range with the ETag kept in an xattr on the partial file), and an asset split into
parts goes on inside the part. Against the releases: Nano stopped at 700 MB, killed at 905 MB and
finished, Small stopped in its second part and finished, both byte-identical to a straight download; OCR
stopped at 1,200 MB and gone on from there. 20-24 MB/s here before and after: the link's. A partial file
from another source or of an asset published since starts over (`ReleaseDownloaderTests`), and the
Hugging Face copy is not turned to while part of the release's is there. `omni-verify fetchmodel
<nano|small|ocr|decision> <dir> [stop after MB]`.

THE NEURAL ENGINE. The text program is baked (its weight file written from the app's weights and
checked against the recipe's SHA-256); v5.1's text tower writes another file, so v5.1 had no Neural
Engine text until the recipes gained `generations` ({"v5.1": digest}, `omni-verify anerecipe <model>`)
and the compiled program's stamp named the digest it was built from (an upgrade must not run v5's).
The towers are block programs with the weights passed in: nothing to rebuild. v5.1 against the GPU
(`aneengine`, `aneprogram`): Nano images 0.99864 / 0.99918 min / median (v5 0.99681 / 0.99902),
audio 0.99812 / 0.99904 (v5 0.99784 / 0.99899); text against fp32, queries 0.99591 / 0.99902 and
passages 0.99687 / 0.99828 (Nano), 0.99893 / 0.99991 and 0.99941 / 0.99986 (Small). Small's images
0.99874 / 0.99925 and audio 0.99915 / 0.99961.
- SEARCH QUALITY IN THE MODE (`eval --ane <cache>`: indexed and searched there), ALL R@1 / MRR: Nano
  0.87 / 0.917 (GPU 0.86 / 0.914), Small 0.92 / 0.949 (0.92 / 0.947). Nothing handed to the GPU.
- IN THE APP (`modestress/stress.sh`, both sizes; the bed is omni-eval-2 now, and a missing bed is an
  error: it ran on nothing and read as an empty index): the process's own GPU time 4 ms at launch and 0
  through indexing for Nano, 11 ms for Small's launch and one-time build, 0-2 ms a phase after; every REST,
  MCP, CLI and tag_image request answered, to the GPU and back. One-time build here 167 s Nano, 407 s
  Small, search and text ready after 30 and 117 s. A tag_image on Small waited 29.5 s once: the largest
  picture sizes were still compiling behind it, on the Mac's one compile queue; once per Mac.
- THE UPGRADE IN THE MODE: v5 Nano to v5.1 with the kinds coming in one after another: the stamp waits
  for the last of them, 130 s after the click (82 of them the Neural Engine getting ready), every row
  there, no text embedded.

THE TOOLS. `Tools/installed-model.sh [nano|small]` is the scripts' default model (an upgrade removes
the v5 folder they used to name) and `installed-model.sh name <dir>` the name the eval's index of it
carries (`index-<model>-<width>-<tree>`: v5 and v5.1 Nano are both a "nano" folder of width 768, and
the second was scored on the first one's cached index). v5 Nano is kept at
/Volumes/han2tb/ai-models/jina-embeddings-v5-omni-nano for the tests and A/B.

## The batch that began again (2026-12-22)

Han's Omni, 0.22.1, up 23 hours: 2,058 minutes of CPU (a core and a half the whole time), no file indexed
since the evening before, `docs/notes/index.md` changed at 17:45 the day before still "queued", and an agent's search
0.7 s at the median and 2-5 s at the worst. Read off the live process (`sample`, `lsof`, `file_status`),
never touched. It is the watcher batch of 2026-12-12 again, with files that are there:

- AN EVENT IN `node_modules` WALKED `node_modules`. `updateOutcome` walked every folder an event named with a
  crawler rooted at that folder, which knows only the rules below it; the caller is told to test the
  folders above (`admitsEventPath`'s comment) and did, for files, after the walk. So an `npm install`'s
  9,000 folders were each walked to their end (a file ten folders down ten times), every file looked
  up in the store on the queue searches wait for, and then refused. Of a day's 162,000 changed paths
  (FSEvents replayed), 8,933 of the 9,433 folders to walk lay in `node_modules`, `.build`, `.git` or a
  browser's cache.
- THE BATCH NEVER ENDED. Looking through it took longer than changes may wait (34 s here), so it was
  cancelled, and only the gone paths were not queued again: 125,620 came back every time. A status file
  another program writes every 15 s made sure of a next change.
- AND EVERY SEARCH PAID. `storedFiles` held the store queue for 4,096 paths at a time, 57 ms at the
  median on the efficiency cores, where macOS runs an app in the background. A served search visits
  that queue 10-20 times. This is what "Agents' second searches" could not reproduce in October.

NOW:
- `OmniIgnore.liesInExcludedFolder` answers for a batch, folders cached. The watcher's own queue drops
  such an event before it reaches the main thread (`restartWatcher`; the rules follow `ignore` through a
  lock), and `updateOutcome` looks at neither the disk nor the tree of one that gets that far. A file
  indexed before its folder was excluded still leaves on its event.
- Each tree is walked once: a folder below another of the batch's is that one's, unless it is another
  volume.
- `UpdateOutcome.settled` holds everything there is nothing left to do for, present or gone, and `owed`
  the files a settled folder still has to have read. The caller queues again `paths - settled + owed`:
  every retry is smaller, so there is a last one. The looking-through runs to its end once cancelled.
- WHAT AN EVENT NAMES IS IN THE INDEX BEFORE THE FIRST WALKED FILE IS READ. The files owed come back as paths, so
  the caller says which they are (`later`) and they go last; and the texts staged by length are flushed where
  the walked ones begin. They never were: a save longer than the notes of a folder being copied in waited for
  all of them, whatever its place in the queue (WatcherBacklogTests.testASaveGoesAheadOfWhatAFolderStillOwes).
- An added folder is the user's word against any rule: neither it nor a folder above it is dropped as "inside
  an excluded folder" (a rename of one in iCloud Drive, a rescan of `~/Library`), and it is walked for itself.
- `file_status` names the rule that leaves a file out. During a pass it said "NOT indexed yet", which never ends.
- `lookupInHolds`: the store's lookups over many keys (`storedFiles`, `foldersWithRows`, `lastWritten`) let the
  queue go every 4 ms, by the clock.
- The names of files on their way are asked in the sets they are in, not joined into a new one on the
  main thread for each callback (0.5 s of every 5 in the sample).

`omni-verify eventbench <index clone> <events file> <roots> <policy file> [limit] [tries]`, the real 158,735 paths on a
settled bench clone (2.68M files), a search every 50 ms beside it:

    on the efficiency cores     0.22.1: 158,735 -> 128,586 -> 125,680 -> 125,680, nothing indexed, for ever
                                now:    158,735 -> 2,458 -> 789 -> 423 -> 179 -> 71, 1,607 files in the first
    at full speed (x2)          0.22.1: 32.2 / 32.2 s; now 23.7 / 23.6 s; 2,343 files both

Through the app (`Tools/agenteval/install-probe.sh`, `LOWPRI=1`: 36,000 files of an install every 25 s for 150 s,
0.22.1 against now): saves in the index 10 of 15 after 15.8 s (p50; 44 s the slowest, 5 never) against 15
of 15 after 0.5 s; the app's CPU 296 s against 79. WatcherBacklogTests, each failing with its fix
taken out.

TWO TRAPS. An old index clone finishes its own migration at the first open (minutes), and a tool that
leaves by `exit(0)` leaves its log unfolded: settle a base clone, close the store, clone that. And a Mac's
event ids can start over (the saved checkpoint read 600,401,717, the system's own id 169,794,889): a stream
from a checkpoint ahead of the counter replays nothing, and only the launch's pass covers what
changed while the app was closed. It always runs, so nothing was changed for it.

## A search between two layers (2026-12-22)

WHAT A SEARCH WAITED FOR WAS NOT THE GPU. `querylat` gained two arms beside `ungated` (one tiny MLX operation, as a
store's scan submits it): `metal`, the same size of work on a command queue of its own, and `own`, through MLX on a
stream of its own. v5.1 Small, text indexing beside them, p50 / p90 ms: ungated 78.7 / 147.5, metal 0.4 / 1.2.
Two causes, taken apart in a copy of mlx-swift with upstream's #474 (0.33.0: `eval` waits outside `evalLock`):
- `eval` and `asArray` hold mlx-swift's one lock for as long as the GPU takes (0.31.3). With #474 and a stream
  of its own, an operation beside PICTURE indexing waited 0.5 ms (16 before).
- Beside TEXT it still waited 62. `async_eval` blocks inside the lock itself once ten command buffers are in
  flight, and a batch is more than that. A newer mlx-swift would not have fixed it.

SO A FORWARD IS SUBMITTED A FEW LAYERS AT A TIME (`LayerPace`: the text backbone, the vision tower, the audio
tower), as the decision model's always was, and the hand-over that was asked between batches
(`yieldToWaitingQuery`) is asked between groups. It waits out a store's scan as well (`GPUInteractive`), and takes the GPU
back for at least 8 ms between two hand-overs, or agents searching without a pause would leave indexing
nothing. Audio had no hand-over at all (a 16-clip batch: 0.97 s). `querylat`, p50 / p90 ms, before -> after
(served: no warning; idle is 10.1 / 13.0):

    v5.1 Small          text indexing                   picture indexing
    typed               83.4 / 132.1 -> 15.1 / 17.2     46.4 / 83.4 -> 14.0 / 54.6
    served, the first   100.2 / 129.4 -> 43.6 / 52.6    55.5 / 204.1 -> 42.5 / 58.6
    a store's scan      78.7 / 147.5 -> 7.1 / 9.4       9.9 / 40.0 -> 3.0 / 14.1

  A served search within two seconds of another takes the typed row's time: groups are 2 ms then, 20 ms when
  nobody has searched (`GPUInteractive.recent`).
- HOW MANY LAYERS IS TIME, NOT A NUMBER. One layer at a time cost Nano 9% of its throughput and Small 5%; groups
  of 20 ms with two waiting 0-1.3% (`embbench`, interleaved: Nano 84.7k tok/s against 84.0-85.0k, Small 20.36k
  against 20.3-20.7k), short texts nothing. The rate is learned from the forwards themselves, by whose layers
  they are, so a small GPU gets one layer at a time by itself. (First version: groups of four and three in
  flight, on a 12-layer model: two groups never finished within one forward, and nothing was learned.)
- THE SAME BITS. The eval bed indexed by both builds: every picture, scan, video and recording identical, 3,256
  of 3,281 text rows; two runs of the OLD build differ in 30 (what batches together). Eval equal to three
  decimals (Nano 0.913, Small 0.952). QueryHandOverTests, with a query inside one text batch and one batch of
  recordings.

EVERY INDEXING PASS HAS A PLACE TO GIVE WAY (2026-12-23, 0.23.1). 0.23.0 left out the paths that take one item at
a time: a video segment (the longest forward there is: 32 frames, 1.25 s on Small), one picture a hold while
somebody types, tags made again and their crops, the tag prior's seed, and the GPU's fallback in Neural Engine
mode. Found reading the code for the paper. `querylat`'s new `video` arm (32 frames of 1280 x 720, v5.1, 0.23.0 ->
now, p50 / p90 / max ms):

    Nano    typed 202 / 366 / 384 -> 27 / 43 / 57       served 156 / 374 / 381 -> 43 / 52 / 57
    Small   typed 563 / 747 / 855 -> 59 / 85 / 88       served 747 / 941 / 1,201 -> 65 / 83 / 86

  A segment alone takes as long as it did (Nano 395.5 -> 396.2 ms, Small 1,250 -> 1,255), pictures and text beside a
  search are where they were, and `mediaparity` prints the same digits. In the app (48 clips, Small, a REST search
  every 0.7 s, builds in turn twice): p50 173 and 111 -> 20 and 20 ms, worst 621 and 148 -> 37 and 31, the pass
  15.1 and 13.6 s -> 14.7 and 14.4. QueryHandOverTests: the same bits with a
  query let in, and each half fails with its hand-over taken out.

THE TOKEN TABLE STAYS IN ITS FILE (`TokenTable`; the idea is mlx-swift-lm #708's): 197 MB of Nano and 311 of
Small sat in GPU memory for a few hundred rows a batch. Mapped, MLX's peak on Small is 3,821 -> 3,524 MB, speed and
vectors the same. Only from an internal volume: a mapped page of a drive that was pulled out ends the
process. THREE PLACES READ IT, and a grep that skipped lines with a comment showed two: the third was the
compiled query graph, and `firstforward` crashed on it.

NOT TAKEN from the same survey: moving the pin (0.33.1 decodes 219 tok/s against 293 without `NDEBUG`, core 0.33
drops macOS 14); E8Q codes; StreamEmbed (vectors move, on a model not tuned for it); centring the one-bit
codes (turbovec): recall@120 on 1M bench rows 0.971 as shipped against 0.888 and 0.885, better in one arm
of three.

## Every surface at once (2026-12-22)

`Tools/agenteval/allpipes.py`: an isolated app on the eval bed with 300 notes and 12 pictures landing every 5 s, and
23 callers beside them for 60 s (8 MCP text searches, 4 with sheets, 2 REST, 2 `omni`, 4 embedding 256 texts a call,
`read_file`, `search_inline`, `tag_image`, `initialize`; `--heavy`: an OCR page and a `decide` too). 0.22.1 -> now, ms:

    v5.1 Nano, --heavy   p50 / p90 / max            now                    calls
    MCP search           839 / 1,398 / 3,848        134 / 221 / 1,472      526 -> 3,172
    with a sheet         882 / 1,465 / 4,764        191 / 281 / 1,444      245 -> 1,138
    REST search          824 / 1,328 / 4,768        76 / 127 / 1,361       134 -> 1,418
    read_file            777 / 1,345 / 3,322        64 / 114 / 1,150       62 -> 463
    decide               1,379 / 2,157 / 7,936      811 / 1,104 / 4,581    16 -> 20
    embeddings x256      1,826 / 2,593 / 4,912      5,366 / 6,725 / 8,115  123 -> 45

  Indexing kept its pace (269 and 238 files in the minute), the footprint 24.0 GB both, no swap. What bulk
  embedding loses is what the searches gained. The one long wait left is the first second of a new copy of
  the app (Metal's compiler, once per install).
- BULK EMBEDDINGS HAVE THEIR OWN QUEUE, two wide (`ServedWork.bulk`): four calls of up to 2,048 texts held all four
  places a search needed before its priority on the GPU could count. And they go the indexer's way
  (`embedBulk`: by length, 8 wide): 582 texts/s against 439 for 48 as they came on Nano, 149 against 112 on
  Small, where a query beside them waits 20 ms and not 363 (`servedembed`).
- A CALLER THAT LEFT: `decide` ran every abandoned request to its end ahead of the live ones. Three states of
  24,000 words asked and hung up on after a second, then a short one: 29.2 s -> 0.1. Embeddings stop between
  windows too. Only long calls are watched, since a watched one gives up its kept-alive connection.
- PICTURES ARE DRAWN ON `ServedWork` ("The link that led out of the folder" left it): sheets and thumbnails
  ran on the concurrency pool.
- CONTENT ONLY IN ICLOUD IS NOT DOWNLOADED FOR AN ANSWER: a sheet opened up to fifty such pictures. A result
  keeps its line without its picture; `read_file`, `ocr` and `tag_image` say where the content is, as `read_file`
  did for text. A linked Mac's fetch starts the download and says to try again, where it held one of the
  four places until iCloud was done. By the code: no such file could be made here to run it on.
- THE DECISION MODEL'S 14.6 GB COUNT when an OCR batch is sized (`OCRBatchPlan.decisionBytes`), both add-ons'
  weights go at once on a memory warning if nobody is using them, and what the embedding model holds is not
  measured while another's weights are up.

## What agents do with a search (2026-12-23)

Read from this Mac's own transcripts, on this Mac: 459 sessions, 856 searches over about two weeks, on 0.22.1 with v5
Nano. A hit counts as used when the session names its path afterwards (read, opened, quoted), so every number is a
lower bound.

- A THIRD ARE ASKED AGAIN. 110 of 333 searches with a query were followed by another on the same thing after the answer
  was read. Counting any search within a minute says 234 of 344, and is wrong: most of those are different
  questions sent together.
- PICTURES STOOD FIRST AND WERE NOT WHAT WAS WANTED. With no kind asked for, a picture led 221 of 760 searches; those
  led to a used hit 14% of the time against 21.5%. By rank 1, text was used 10.4% and pictures 3.2%. The pictures are
  on the subject (charts, page renders of earlier runs), so it is not an unrelated picture lifted by chance.
- V5.1 PUTS THAT RIGHT BY ITSELF. The same questions scored with v5.1's picture vectors and its lift (the
  reconstruction agrees with the logged scores, median 1.3 points under): a picture beats the best text in 27 of 701
  instead of 199. Of 151 searches with a used hit, 110 have one in the first three instead of 101, and MRR is 0.605 for
  0.579. No ranking code was changed.
- LOGS OF AGENT RUNS ARE 46% OF THE TEXT HITS and 2.3% of them are used, against 11.5% for other files. Left indexed: agents
  leave folders out themselves (101 of 856 searches pass `exclude_folders`), and the files are not copies of each other
  (pi.log shares 41% of its text with events.jsonl, session files 22%). To look at again after the upgrade.
- LATENCY BEFORE 0.23, from serving.log, 8 to 23 December: p50 762 ms, p90 2,302, p99 5,130, max 10,083 over 344
  searches. To be read again on 0.23 after some days.

## The upgrade on a Mac that never rests (2026-12-23)

Han's own index went from v5 to v5.1: 590,000 files, 194,000 of them pictures, recordings and videos to read again,
with agents writing files all the while. Settings said "less than a minute left" with 167,000 pictures to go, and the
GPU was busy a quarter of the time. Followed for two hours from outside (110 one-second samples of the live app, its
own GPU time from ioreg, the index read-only), then reproduced on a generated corpus.

- THE TIME LEFT COUNTED ONLY WHAT HAD CHANGED. `isWork` asked for a file's date and size and not whether a rule reads
  it again, so a media campaign - and a forced pass - was no work at all: `time-left 0.0s` from the first second to
  the last. It asks what the pass asks now (`rereadsNow`).
- A PAUSED PASS FORGOT WHAT IT KNEW. File events pause it every half minute on a Mac at work, and each new pass counted
  from nothing: a second walk over every folder, headers of 21,000 recordings and videos read again, no estimate until
  that ended, if it did before the next pause, and a bar that ran 1% to 90% and back. `Indexer.PausedWork` carries the
  work left, what was said of it, and the clock time the parts took against what the costs priced, which is how the
  time file events take gets into the estimate. Same settings only, never after a `.discard`, never for a forced pass;
  the count walk goes a root at a time, so a pause keeps the roots it has. The bar is the share of the time
  (`IndexProgress.timeDone`), and Settings goes on saying "Indexing..." while events are taken in
  (`AppModel.passGoesOn`): it said "Up to date" for two seconds at every pause.
- EVERY RESUME ASKED THE INDEX ABOUT EVERY FINISHED PICTURE, ONE AT A TIME: a statement prepared and SQLite's read lock
  taken for each. `passbench <v5.1> 100000 images 3 upgrade`, which is that case: 16 us a file against 2.7 with no
  upgrade open, and the pause limit (`fsWaitLimit`) was set by the 2.7. Asked of a wave at once
  (`VectorStore.mediaWritten`, `askRereadsAhead`), one read transaction a hold for every lookup of `lookupInHolds`:
  10-11 us. In the samples this was 4 of 110 s with an eighth of the pictures done, and it grows with them.
- A VIDEO WAS PRICED AT THREE TIMES ITS MEMORY. `estimatedDecodedBytes` gave a clip's 32 frames the 12 bytes a pixel of a
  preprocessed picture; they are held as decoded, at 4. At 403 MB each, the 1 GB a default install gives the decode
  stage let one clip decode while one waited for the GPU, whatever the Mac. At 134 MB (`imgindex <model> <dir> video 3`,
  three rounds, arms alternating): 84 clips in HD 48 s -> 17 s, footprint 2.5 -> 2.6 GB, the decoder's own process
  146 -> 190 MB; ten 4K clips 7.3 -> 3.4 s, 3.4 GB either way.
- TOGETHER, through the app: 60,000 notes, 1,300 pictures and 168 clips upgraded with a file changing every 2 s: 217, 215 and
  226 s before, 176, 179, 179 and 167 after, with Han's own upgrade on the same GPU throughout. The first estimate was
  199 s for 176.
- WHAT IT WAS NOT. The pauses looked like the reason it was slow and were the smaller part: of the 110 samples 54% were
  embedding, 21% the agents' new files (work, not waste), 20% everything else, waiting for a decode most of that.
  The footprint of 22-24 GB for a minute or two at a time was the decision model, loaded for an agent's `decide`,
  not indexing (audio peaks at +1.5 GB, pictures at 5 GB in all).
- A MINUTE WITH NOTHING STORED is one long video: a new one among the file events is embedded whole before its rows are
  written (`streamedVideo`, waiting on `copyCGImage` frame by frame). Caught by a trap that samples the app after 45 s
  without a stored file. Four such minutes earlier, 18:25 to 18:29, were most likely the same and were not sampled.

## Read, and nothing in it (2026-12-24)

Han's upgrade to v5.1 ended with every picture, recording and video read again and 805 of 812 scans. The seven left
were PDFs that need a password, holding 40 blank pages from builds before 2026-11-03 ("A BINARY WITH A TEXT
EXTENSION", above), and the index was stamped v5.1 with those rows still v5's.

- A FULL PASS KEPT THE ROWS OF A FILE IT HAD READ TO NOTHING. It counted the file as skipped; the watcher's batch takes
  the same file out. So a file emptied while the app was closed stayed found by its old text for good, read again on
  every pass. One rule for both now (`DecodedItem.nothingInIt`: read, not merely unreadable, and nothing found; a file
  under Settings' minimum sizes too), its rows leaving at the end of a complete pass with those of the files gone from
  the disk. A stopped pass takes nothing out.
- A PHOTOS PICTURE THAT DECODED TO NOTHING SAID "EMPTY". It is one that cannot be had now (iCloud alone), and nothing
  acted on the word until this change would have deleted it. It says unreadable.
- AN UPGRADE THAT HAD ENDED HAS NO RULE THAT READS THOSE FILES AGAIN: their dates have not moved. `media_left_v1`, not set
  on an index whose campaign ended in 0.22.0 to 0.24.0, has one pass ask once more for media rows from before the
  campaign (`mediaWritten`, the price of a pass with an upgrade open, once), and the stamp sets it.
- A PICTURE THAT COULD NOT BE READ WHILE THE UPGRADE RAN kept the old model's vector for good: only documents and long
  texts were remembered as owed. Its folder is owed now, as theirs is. Not a Photos asset: a library kept in iCloud
  would be asked for on every pass, for good.
- THROUGH THE APP, on 108 generated files: indexed by 0.24.0 under v5, seven blank PDFs swapped for locked ones of the same
  size and date, upgraded by 0.24.0 (stamped v5.1, seven left), one text emptied while closed (0.24.0 still finds it).
  This build on that index: seven and the emptied one gone at the first launch, no picture embedded, the next launch the same.
- COST: a pass over 100,000 unchanged pictures 2.8-3.0 us a file with the change and without (three rounds, arms
  alternating); with an upgrade open, which is the one pass more, 8.5-11.6 either way (five rounds).

## What Omni holds, and what an index is on the disk (2026-12-26)

Han: "the goal is to improve 3x performance without sacarficing any feature or user experience". Everything below against
0.25.0, arms alternating, on APFS clones of the 9.7M-passage bench index and of a real one. Where it came to 3x: memory at
rest, the identifiers' file, the first download, a search in Neural Engine mode. Where it did not: typing 2x, opening 2-3x, a bulk delete 1.7x, updates 1.1x,
a search that was 4 ms and still is.

- THE MODEL IS A FILE, NOT A COPY OF ONE (`ModelFile`). Its tensors are arrays over the mapped safetensors, no copy, when they are
  stored in the type they are computed in, which is all of a released model: at rest 1,851 -> 152 MB. The pages are clean, macOS
  takes them back when it wants them. A Hugging Face snapshot, whose adapter is merged at load, is copied as before.
- AND A MODEL LET GO WAS STILL MAPPED (fixed 2026-12-27, 0.25.2). mlx-swift 0.31.3 retains what a finalizer captures
  (`FinalizerCaptureState`) and never releases it, so every engine that was replaced - a part of the model fetched, the other size, a setting that
  loads again - left its files mapped, 1,895 MB each time. Found by the benchmark on an M4 Pro: at rest ~725 MB in
  the run that fetched the audio part, 490 in the next. An array over somebody's memory is made with `MLXArray(over:keeping:)`, whose finalizer
  empties a box. With it 355 to 559 on that Mac, and 2,125 MB mapped where it was 2,702. `omniMappedModelBytes` fell to nothing all the while (it counts what is under
  arrays); EngineReleaseTests asks the kernel what is mapped (`proc_pidinfo`). In a heap dump, read it off the
  counts: 750 deleters for 750 live weights, and 262 capture states more.
  Whoever read the file through a bare pointer had been safe only by that leak: the two that do (`TokenTable`, the
  decision model's words) hold their owner while they copy. Proven with engines replaced under four embedders, and `modestress` through the
  app from the Neural Engine to the GPU and back: 321 answers, none failed, none empty.
- THE EXACT TIER'S MATRIX IS THE VECTOR FILE (`Vec16Buffer.gpuRows`), 946,000 rows 1,603 -> 150 MB, and THE 1-BIT SCAN'S CODES ARE A
  FILE OF THEIR OWN, `index.sqlite.codes`, mapped, where they were copied out of `.quant` into memory. 9.73M passages at
  rest 3,800 -> 841 MB; the app with a small index 2,414 -> 520. The codes are claimed in `meta` (`codes_rows`) only after an
  msync, off the queue, and a sample of 256 rows is held against the vectors when they are taken up, so a kill leaves codes
  that are right or none. The first search after an open no longer builds the scan (up to 42 s on cold pages).
  `searchreal` digests the same, p50 4.3 ms either way.
- THE ROW FILE SAYS A FILE'S FACTS ONCE (`RowFile`, omni-rows-3): 24 bytes a passage, the file's own once, folders once;
  955 -> 470 MB, written off the store's queue as a clone with only the 256 KB blocks that changed. Read into memory it
  left freed `malloc` blocks that macOS never took back (`malloc_zone_pressure_relief` returns 0), so it is mapped. The
  large index opens in ~500 ms (1,900), the settled bench clone in mutbench in 1.9 s (3.6). An older row file is not
  read: the first open after the update scans the database once, 18 s at 10M passages.
- THE IDENTIFIERS' INDEX KEPT EVERYTHING IT HAD EVER SEEN. 63% of the contents in a real `.ids` were of no file. `IDIndex` is
  sorted runs of 48-bit hashes now (`index.sqlite.terms`), merged by eights, a merge dropping what no file holds. The old one
  is taken over in the background without reading a file again: 5,440 -> 472 MB, 4,000 of 4,000 identifiers answered the same,
  a lookup 1.01 -> 0.02 ms. SIGKILL at 9, 25, 40 and 70 s of it, reopened each time: the same answers.
- A MERGE'S ANSWER STANDS FOR ALL OF IT. A merge asks the store in ranges which contents a file holds, and a later range that overlapped
  an earlier one wrote over answers already used: a content let go and back again in between lost the identifiers left out by then, and kept a
  record that said it had been read. Found by the randomized test failing once under load; two likelier causes were
  written up first and neither could be made to happen (`testAContentBackInTheMiddleOfAMergeKeepsAllOfIt` does). A failed read
  gives a merge up now where it read as the end of a run, and `close()` waits for merges, before the files are moved or opened again.
- MOVING AN INDEX LEFT PARTS OF IT BEHIND: `.ids`, `.enriched`, streams.json, costs.json and `turns`
  (`IndexRelocation.fileNames` is the one list, and deleting an index uses it too).
- A CHECKPOINT HELD EVERY WRITER WHILE IT WROTE 17,000 SCATTERED PAGES. "Heavy CRUD" above found the RESTART as long after a 40 ms
  pass as after a 1.6 s one, and so not the copy; right, and the rest was missed: SQLite syncs the database at the end of a
  pass only when it has the whole log, and under a bulk write the writer has always added a frame, so the RESTART wrote them
  all, 640-940 ms a time behind the write gate: 12.8 of the 26 s of a 20,000-file delete. The checkpointer writes them out itself first
  (`writeOut`, through SQLite's own file: closing another descriptor would drop the process's locks), and passes over what
  came in meanwhile. Up to 65,536 frames: at
  20,000 the log is half as long and the wait 8 s where it is 4.9.
- THE WARM BEFORE A DELETE READ THE FILES ON ONE CONNECTION and only their contents on four. Both on eight: 10.8 -> 4.8 s for
  20,000 files (sixteen: 4.6-5.0). The delete as a whole, searches beside it, two rounds: 30.4 and 34.2 s -> 18.3 and 19.8, the longest
  search 352 and 360 ms -> 277 and 306. Searches meanwhile are slower at the median, 9 -> 15 ms: the writer no longer idles
  half the time. A folder of 2.4M files:
  485 s -> 328 and 426, the longest search 1,776 -> 604 and 1,304 ms, the median 7.3 -> 7.5 and 12.3.
- AND WRITING EVERY PAGE OUT BEFORE THE GATE WAS WORSE, measured on that folder: 400 s, but searches 60 ms at the median and 18 of them
  over a second (6.3 s at most) behind flushes that no pause of the writer broke up. So was a log of 512 MB, which writes the random pages of the
  two key-ordered indexes once instead of ten times: 330 s, 60 ms, 3.4 s. What is left of a delete is the pages it touches, two writes
  each at the commit: every content's key is a random page of its own.
- A SEARCH IN NEURAL ENGINE MODE SPENT 7 MS SCANNING AND 70 ON MASKS. The scan is native, and what followed was MLX on the CPU, where a scatter is an
  iterator's step an element: the positions no row points at (3.8M on the bench index) struck out of the scores for every query, and for a
  filter the mask turned over from passages to contents, for every query too. The first is a loop over the list now, the second is
  kept with the filter it is of (in either mode: `selectMaskGPU` holds it by content). 9.7M passages: 77 -> 17 ms, as served, always with a
  filter, 265 -> 20; the first with a new filter 385 -> 116. Digests the same in both modes (`OMNI_COMPUTE=neuralEngine omni-verify searchreal`).
- A SERVED SEARCH TAKES ITS QUERY'S VECTOR WITH IT to the linked Macs of the same model (as the window's does), and the app
  stays out of App Nap from a request until 10 s after it (`ServedAwake`): the first served search of a napping app 64 -> 28 ms.

## The model in packs, and its part for sound (2026-12-26)

Han, at 3.1 GB on the model's page: "make sure we r not wasting some space". What was in it: the audio tower 1,272 MB of either size (67% of
Nano, 41% of Small), the text backbone 250 / 923, the pictures' 176 / 612, the token table 197 / 311.

- THE PART FOR SOUND IS A FILE OF ITS OWN (`ModelParts`), downloaded when a pass or the watcher first leaves a recording or a video
  (`OmniEngine.deferredKinds`, `Indexer.onLeft`), or a recording is dropped as a query. Nothing else waits for it.
- PACKED (`ModelPack`): the two bytes of a number on lanes of their own, each LZMA in 4 MiB blocks, sizes and SHA-256 in the head. The high
  bytes shrink to about a third, the low ones do not. 623 -> 425 MB, 1,846 -> 1,261, the part for sound 1,272 -> 842, a tokenizer 17 -> 2; opened in
  1.3, 3.8 and 2.5 s. Bit for bit: `omni-verify packmodel` unpacks and compares all 751 and 1,095 tensors before it says so.
- TOGETHER a new install downloads 0.43 GB (1.90 before), Small 1.26 (3.12), and either 0.84 more if there is something to hear.
- QUANTIZING THE AUDIO TOWER WAS MEASURED AND NOT DONE: cosine against the reference 0.99987 at 8 bits, 0.99867 at 6, 0.98443 at 4 (0.99996 as it
  is), for another 0.3 GB that nobody waits for any more.
- An install that has the one file keeps it; Hugging Face, the fallback, has the one file too. The packs' release is
  `embed-weights-v5.1-packed`; the older tag stays for the versions that ask for it.
- THROUGH THE APP from a local server (`OMNI_WEIGHTS_URL`), on the eval's bed: started on the 0.62 GB file, the part for sound there 5.7 s later, recordings
  and videos found after the pass that follows; the same in Neural Engine mode, whose audio programs take the weights from it.

## The identifiers' runs, a content each (2026-12-27)

`IDIndex` queues what the writers hand it and writes the queue as one sorted run. The queue had the writing connection's lock, which
`drain` holds while it writes: a caller waited for that, queued one content, and the next drain wrote a run of that one content.
100,000 contents one after another, as the benchmark's store is written, made runs faster than merges took them away, and the store was not
finished. The queue has a lock of its own now (`testManyRecordsInARowAreWrittenTogether`).

## A number from outside (2026-12-30)

Issue #36 was a rectangle with no middle handed to AppKit (ui.md, "A part with no middle"). Han: "find if anything else like that will have
similar bugs/crash". Three readers went through the app for the same shape: a value that comes from OUTSIDE the code that uses it (a
pointer, a request, a file's header, another Mac, a field typed into, a view's state of the data before) handed to something that
traps on it or raises. Each finding was reproduced or read to its trap before it was changed; what could not be made to trap was
left alone.

- `Int(_:)` IS A TRAP FOR WHAT IS NOT A NUMBER AND FOR ONE PAST THE RANGE, and so is `Int32(_:)` of a larger Int and an index.
  `Int(saturating:)` (Saturating.swift) is what such a number goes through now: no number is 0, past the range is its end.
- THE SERVED VALIDATOR QUIT THE APP IN THE MESSAGE THAT REFUSES. `invalidArgument` wrote the number it refused as `String(Int(x))`:
  `"top_k": 1e30` in a tool call, a REST search or a `tag_image` is finite and whole, and saying so took Omni with it for every
  client. `Tools/agenteval/numbers-probe.py` sends thirteen such numbers to every argument a tool's schema calls a number, and to
  the REST routes' fields, 403 calls: the build before quit at 89 of them (five of the numbers, in fifteen arguments of
  `search`, `search_inline`, `read_file`, `tag_image` and `/v1/search`), this one at none. A whole number no Int holds was also read as
  none given (`as? Int`): `"line": 1e30` answered with the file from its first line. It is refused as out of range.
- JSON IS ASKED BEFORE IT IS WRITTEN. `JSONSerialization.data` raises an Objective-C exception for a number that is not finite, which
  `try?` does not catch, on the line whose comment says a NaN in a vector becomes a 500. `isValidJSONObject` first: 40 us for 50 hits
  and 130 us for a vector of 1,024, a third of the writing.
- A PAGE THAT IS A STRIP. `OCRPreprocess.contain` rounded the short side of a page over 2,048 times as long as it is wide to no
  pixels, and the resample divided by it: `/v1/ocr`, the `ocr` tool and the OCR workspace on a 6000 x 2 picture. One pixel at least.
- A SOUND FILE'S RATE is a float in a CAF's header and AVAudioFile hands it on: at 0.01 Hz a segment was no frame long and the file's
  frames were divided by none, in the indexer, at every launch. No rate under a frame a segment is read.
- A WORKBOOK'S OWN REFERENCES: a style below zero (`s="-1"`) indexed the styles, a row at the end of the integers overflowed at the
  row after it, a column of twenty letters overflowed in the letters. A reference past any sheet is not taken, and the cell is the
  next one, as with none. An iWork message longer than an Int ends its archive.
- WHAT ANOTHER MAC SENDS is that Mac's word: a hit's length in seconds became an Int in a row and in a served label, a file's size
  counted the slices to fetch, a filter's recents went into an Int32. Bounded where they are read (`LinkWire.Hit.hit`, `Filter`,
  `RemoteFiles.downloadOnce`); a listing whose times are not in order is no listing.
- THE REST: a PDF whose first page says it is 1e23 points wide (Core Graphics hands that on; at 1e30 it gives no page) in the
  thumbnail; a screenshot whose file states a density that is no number; Settings' two fields for the smallest picture and the
  shortest text (twenty digits, "1e30" or the infinity sign, typed or pasted); a line number past an Int32 in a passage opened
  at its words; a time locator past ten years; `omni search --min-score nan`.
- NOT A NUMBER BUT THE SAME SHAPE: the folder map drew a folder's kept map once with what the view held of the map before
  (ui.md, "A map held from the folder before").
- `OutsideNumbersTests` has each of the library's; the app's are in the probes (`numbers-probe.py`, `shotdrag-probe.sh`,
  `mapswitch-probe.sh`).

## What is served stays English (2026-12-30)

The app is in eight languages now (ui.md, "Eight languages"); what it serves is not, by decision.

- A TOOL'S ANSWER IS READ BY A MODEL AND COMPARED BY THE EVALS. An MCP tool's text, the command line's output, a REST body, a
  log line and `serving.log` are English in one format whatever language Omni runs in and whatever the Mac's region is. The
  words were English already (nothing served goes through the catalog); the NUMBERS were not: `.formatted()` takes the Mac's
  format, and a tool said "66.158 indexed" of 66,158 files on a Mac set to German, which a model reads as sixty-six.
  `Served.locale` is en_US: `.served` for a count ("66,158"), `Served.time` for a time of day ("5:53 PM")
  (App/Serving/ServedText.swift). A number someone reads in a window goes through `Amount` or `.formatted()` and follows the
  region.
- WHAT THE INDEX STORES IS NOT TRANSLATED EITHER. A locator is kept as the engine wrote it ("Page 3", "Slide 3", "Guests
  A12:E21") and a served hit carries it as stored; a window translates it where it is drawn (`Locator.display`). An index is
  the same bytes in every language, and a change of language re-reads nothing. No migration.
- THE ENGINE'S SENTENCES FOR A WINDOW (the waiting screen's reasons, a screenshot that could not be written) are English in
  OmniKit, which has no catalog, and are looked up by their English where they are drawn (`EngineText.shown`), or are a key at
  their source with `bundle: .main` where they carry a value. A tool, a test and stderr get the English.
- THE CHECK: `Tools/i18n/served-probe.sh <renamed app> <new scratch> [control app]`. An isolated instance in English with
  the region en_US indexes 1,200 notes and answers ten things through MCP over HTTP (initialize, the tools' list, the
  sources, four searches, a file's status, a file read, a refused argument); a second one in German with de_DE opens a clone
  of that index and answers the same. 0 of 10 answers differ, and the German launch's pass embedded 0 of the 1,200 (an
  index is the same in every language). The control, a renamed copy of 0.25.4 run the same way: 1 of 10 differs, "(1.200
  indexed)" for "(1,200 indexed)" in `list_sources`, so 0.25.4 already served a German Mac's format to agents and the
  probe sees it. Two indexes written apart rank near-ties apart (a first version of the probe read that as a difference):
  both arms read one index.

## The kinds a rebuild numbered as it met them (2026-12-31)

Issue #37 (Stone-1024, on 0.25.4): a JPEG found only under `--kinds text`, a Markdown file only under `--kinds image`, both "up to
date", after nothing but a restart. Their analysis was right in every part, and so was their one-line fix.

- A KIND'S CODE IS A STORAGE FORMAT: text 0, image 1, scan 2, video 3, audio 4 (`StoreSchema.knownKinds`), on the file row, the
  content row and its snippet row. The store interns kinds in memory (`kindCode`, `kindID`, `idKind`) and seeds those maps from the
  table at open. `wipeChunks` emptied them and did not seed them, so the forced pass that follows a wipe (a new model, another
  dimension, a vector space that differs) numbered the kinds in the order it met them, and `INSERT OR IGNORE` left the `kinds`
  table saying otherwise. From schema v4 (67505fe, 2026-08-11) to 0.26.0.
- THE STORE AGREED WITH ITSELF FOR AS LONG AS THE ROW SIDECAR CARRIED THAT NUMBERING: `.rows` is stamped with `idKind` and adopted
  with it. The first open that read the rows from SQLite (a kill, a crash, any stamp that did not land) read them by the table, a
  picture as text, and wrote new rows by the table beside the old ones. And before that open the index was already wrong wherever
  SQL names a kind by its number: the labels' index (`WHERE kind IN (1, 2, 3)`), `mediaKindCodes`, the durations by kind.
- A SIXTH NUMBER. A hole in the vector file is held in memory under the empty name, interned in its turn like a kind: five kinds
  and that one over 0 to 5 (a healthy sidecar's header ends in `""`). A first run can have written a kind as 5.
- PREVENTION: `seedKindsLocked()` after the wipe's reset, the reporter's line; and an adopted sidecar whose numbering is the
  table's has the table's missing kinds added at their own codes.

THE REPAIR, at open, asking nobody (`KindRepair`, `VectorStore.repairKindCodesLocked`). Two cases.

- THE SIDECAR NAMES THE NUMBERING. Its generation is the index's, so no open has read these rows by the table: every row is that
  numbering's. Each kind column is rewritten by it, one statement a table (a swap needs both halves at once), the generation
  moved inside the transaction: killed before the commit the index is as it was, sidecar and all; after it the old sidecar is
  refused by its generation. Exact, and asked on every open, since only a header can say it (the header alone is read).
- NO SIDECAR SAYS SO: TWO RUNS, AND WHAT IS KNOWN OF THEM. A wipe leaves no row, so the rows are the run numbered as met and then
  the run numbered by the table. A content's id is past every id there when it is written, so the first run is the ids up to some
  point. Its numbering is one to one. A file's name says what its first chunk is, the rule the crawl sorts files by, and what may
  follow (a picture's text; a film's film and sound; a recording's recording; a PDF's or a deck's words and pictures). A file row
  is its first chunk's kind, a snippet row its content's. Nothing else is used: no dimensions, no guess.
  - `through` is the last content a name refuses when read by the table. A row the table numbered is never refused, so every
    content up to it is the first run's.
  - Each number's READINGS are the union over every one-to-one numbering those rows allow (`readings`). One reading: proved, and
    its rows are rewritten. More: open.
  - PAST `through` a content is of either run. Its number's first-run candidates against what its names say: none, and it is the
    table's, as is everything after it; exactly the kind the table gives that number, and it is right either way; anything else,
    open.
  - A FILE THAT HOLDS AN OPEN CONTENT LOSES ITS ROWS, as a deleted file does (`dropUnownedContentsSQL`), and the pass that follows
    the open reads it again: derived state, never guessed. On the probe's index no file; on a copy of a real one with a third of
    its contents renumbered, 3 files of 681,789 (PDF pages a renumbered "text" and the table's "scan" both explain).
  - THE END IS ASKED OF THE INDEX INSIDE THE TRANSACTION (`endsClean`): no row a name refuses, every file row its first chunk's
    kind, no number the table lacks. Not so: rolled back, stamped "unexplained", the index exactly as it was. An index two runs
    do not explain is never touched. A statement that fails (no room, a read that does not return) is no verdict: nothing is
    stamped and the next open asks again.
- WHEN. The whole question is a seek for every file's first chunk: 0.9 s with the pages in memory and 9.4 s with none at 681,789
  files, too long for an open. The first open by this build reads the file rows alone (62 ms there, 1.2 s cold, once): a file
  row its name refuses is what nearly every such index shows, and that open repairs it. An index whose file rows are in order is
  asked the rest 20 s later through a read connection of its own, off every queue (`checkKindCodesLater`); damage found there is
  repaired by the next open. `kinds_checked`: "names", then "1", "damaged" or "unexplained".
- WHAT IT COSTS A DAMAGED INDEX, ONCE. On a scratch copy of a real index's SQLite files (681,789 files, 6.9 million contents) with
  every code renumbered by hand as a first run would have (a copy made to be damaged; `omni-verify kindcheck <copy> rehearse` makes
  the repair, times it and rolls it back): 2.8 s to examine, 14.2 s to rewrite, 4.0 s to ask again. It was 44 s to rewrite until the
  labels' index was dropped for it: partial by code, it held every text snippet of a run that numbered text 2, and taking six
  million out one at a time was 38 s. It is made again inside the transaction (`StoreSchema.snippetLabelIndexSQL`). With the
  earliest third of the contents renumbered: 3.1, 8.6 and 3.6 s.
- A HEALTHY INDEX: Han's, read only. 681,776 files and 12.5 million occurrences, not one exception to what a name says of a first
  chunk, no file row that differs from its first chunk, no snippet row that differs from its content; verdict clean.

NOT DONE. A rebuild from the files for every damaged index: hours of the GPU where a rewrite is exact. Reading the files again
through `replace` alone: a shared content keeps its row and its code (`INSERT OR IGNORE`), and file dedup copies rows as they are.
A tool that repairs: an index is repaired by the app's open, or it is not repaired (`kindcheck` reads; its rehearsal commits
nothing). The v4 tables' own partial index is not dropped for the rewrite: it is slower there and as right.

THE PROOF AND THE TESTS.
- `Proofs/Omni/KindRepair.lean`: for every index two runs explain, a row the repair rewrites becomes what it is and a row it
  keeps carries the table's number (`repair_sound`), from `first_through` (rows up to a refused one are the first run's),
  `go_complete` (the search leaves no one-to-one reading out), `truth_candidate` (also for a number no proved row carries) and
  `kept_right`. Not proved: that it rewrites as much as could be. An open row costs a file read again, never a wrong kind.
- `KindRepairTests` (13): the report's steps with and without the sidecar; the wipe as it was (`unseededWipeForTest`), which
  writes a JPEG as 0 and reads it back as text, so the tests' damage is the bug's; each case of the repair; an index in order
  left alone; rows no numbering explains left alone; 60 random histories against the truth each run (files of every kind, a first
  run, a kill or a clean stop, a second run, files written again and removed), `KIND_ROUNDS=3000 KIND_SEED=<n>` for more: 12,000
  over four seeds, 10,617 repaired and every one equal to the truth, 3,280 files sent to be read again in all, 940 indexes in
  order, 70 with damage no name shows (a first run of text alone), which the check leaves, rightly: nothing reads them wrong.

THROUGH THE APP (`Tools/agenteval/kinds-probe.sh`: 0.26.0 as downloaded against this build, both renamed copies, the eval
tree's 239 files).
- 0.26.0 indexes them, is made to rebuild (`testseam:obsolete:on`, the forced pass), and its sidecar is stamped
  `["audio", "image", "video", "text", "scan"]`: 193 of 239 file rows refused by their names, 394 rows in all. A second index
  takes more of every kind, a kill before the next stamp, and a run that reads its rows from SQLite with one file written again
  and one removed: 197 file rows and 472 rows refused, and held to video 0.26.0 serves 93 documents, spreadsheets and pictures.
- THIS BUILD'S OPEN. The first: 3,294 contents and 193 files by the sidecar's numbering, in 6 to 7 ms. The second: 3,292 contents and
  197 files by names and order, 7 ms, no file to read again. Then `kindcheck` finds no row refused, and each index has the shape,
  file by file and chunk by chunk, of one that was never damaged: the index before the rebuild for the first (the same digest),
  one this build writes from nothing from the same files for the second. The first one's answers to twelve searches are the 120
  that 0.26.0 gave before its rebuild; two of them stand in another place among answers of one score (0.2969).
- KILLED 0.3, 0.4, 0.45, 0.5, 0.6 and 0.9 s after launch, each time on what the kill left: the first open that reaches the
  store makes the repair (0.3 to 0.5 s in, run by run), every later one finds it made, and the shape at the end is the same,
  for both.
- THE CONTROL: this build made to rebuild its own index the same way. Its sidecar's kinds are the table's, no row is refused,
  the shape is the one before the rebuild, the answers are the same 120 in the same order when the rows come from the sidecar,
  and from SQLite the same 120 with two standing elsewhere among equals: an open from SQLite moves answers of one score with no
  repair anywhere (ties go by row order), so that is the store's, not the repair's.
- 0.26.1 AS DOWNLOADED (the release's DMG, notarized, a renamed copy of its app): the same probe against 0.26.0, killed at 0.3,
  0.45 and 0.6 s: 3,294 contents and 193 files, then 3,292 and 197, the same shapes, `instances left: 0; nothing differs`.

THE LEDGER A WIPE KEPT. The first run of that control differed: of two byte-identical scans, one without its page text after this
build's own rebuild, and for good.
- `wipeChunks` left the enrichment's ledger (`.enriched`) as it was: "done" for files whose rows were gone, "backfilled" for an
  index that no longer existed. The rebuild stored the second scan as a copy of the first (the first's content key lands with
  its pictures, its text is added from the lane later), and the enrichment, which gives such a copy its original's text, did
  not run: its ledger said there was nothing to look for. A wipe starts the ledger over (`EnrichLedger.startOver`, after the
  wipe's commit: a kill between the two leaves the index obsolete, and the next launch wipes again).
- THE SAME COPY OUTSIDE A REBUILD: on an index whose enrichment had finished, nothing re-armed it. `Indexer.copied`: a copy of
  a scan or a screenshot whose rows hold no text asks the ledger for its original; not recorded there (its text is not in),
  `backfilled` is cleared; recorded since the rows were read, the rows are read again. And the lane's text lands on every file
  that holds those bytes (`giveCopiesScreenText`).
- ScanTextTests: a wipe starts the ledger over; a copy taken before the text is in. Each fails with its line taken out.
- What that led to on a real index is the next section.

## The text a cancel threw away (2026-12-31)

Found from the section above: the copy without its page text sent me to Han's own index, read only. 632 of its 672 scanned PDFs
held their page pictures and no text (4,113 pages), every one of them indexed since the v5.1 re-read began (2026-12-23 17:48),
the ones that arrived the evening before included; the enrichment's ledger said "not backfilled", and the app was idle. A scan's
words reached search there as a picture of words, for a week.

REPRODUCED with 429 of those scans (201 distinct files, about 2,800 pages) in an isolated instance of the build as it was
(`Tools/agenteval/lane-probe.sh`):
- LEFT ALONE: 407 hold their text when the pass ends, after 877 s (22 have none to read). The pass's end waited 308 s for the
  lane, which is the limit, called it stuck, and the enrichment read the other 101 itself; `lane_owed` was still set at the quit.
- A FILE WRITTEN EVERY 3 s, which is a Mac with an agent on it: the pass is cancelled for the watcher's batch every 32 s, and
  each cancel prints `screen-text added=86 dropped=33`: what the lane had read thrown away, what it had queued dropped. After
  eight minutes, 429 scans and none with its text. Launched again: the enrichment at the first pass's end gave 152 their text
  before the next cancel, the pass said `cancelled=0`, nothing started another, and it was 152 eight minutes later.

FIVE CAUSES, each enough by itself.
- A CANCEL EMPTIED THE LANE (`ScreenTextLane.take`): the reads it had were counted "not done", the jobs it had queued removed,
  and both "left to the enrichment", which runs when a pass ends uncancelled. The lane now outlives the run. A cancel that
  pauses holds it: the scan being read stops between two pages and keeps the pages it has (`Partial`), nothing is begun, what
  is read and what is queued stay, and the run that comes next resumes it (`laneRunBegins`) and adds what is ready. A cancel
  that discards (settings, folders, the index itself) empties it as every cancel did, and those files are the enrichment's.
- A READ BEGAN AGAIN AFTER EACH CANCEL. A scan of 345 pages is 100 s of Vision, and a cancel came every 32: read from its first
  page each time, it never ended. It goes on from the page it was cut at, when the file is still the one that was being read.
- STUCK WAS THE WHOLE DRAIN. The limit for a read that does not come back (`stallLimit`, 300 s) was put on the wait for all of
  the lane: a thousand pages are more than that, the lane was called wedged, and from then on the process dropped every job it
  was handed. Stuck is one page older than the limit (`giveUpIfStuck`, `pageTurn`), for as long as it is.
- A CANCEL AFTER THE WALK WAS NOT A CANCEL. `wasCancelled` was read before the pass's last phases (the lane's text, the
  identifiers, the enrichment); cancelled in one of those, the pass said it had finished, nothing restarted it
  (`fsDrainThenResume` asks `p.cancelled`), and what the phase owed waited for the next launch. `p.cancelled` is asked at the end.
- THE ENRICHMENT BEGAN AGAIN AT THE SAME FILE. It walks its candidates in one order and read a scan itself; a file longer than
  the time between two cancels was begun again each time and nothing behind it was reached. A scan is handed to the lane
  (`Enriched.handed`, recorded when its text lands; one whose read failed there is read by the enrichment as before, which
  counts the passes that fail), scans go first since handing costs nothing, and a file a cancel cut short comes back last
  (`enrichCutShort`) and is then FINISHED: the app asks `Indexer.finishingOneFile` before it cancels a pass for waiting file
  events (`enforceEventWaitLimit`). One such file a pass, for three minutes at most, so that a save waits for one file and
  not a row of them; cut again all the same (a Pause, the limit), it is the next launch's. Without this, a film's
  soundtrack longer than the time between two cancels would be all the Mac did, for as long as files were being written.
- AND: the lane's text lands on every file that holds those bytes (`giveCopiesScreenText`; what it cannot serve, the
  enrichment is told to look for); a file is on the lane once, however often it is handed over; a watcher batch's files are
  read ahead of a pass's backlog (`laneAhead`), a scan of the backlog steps aside for them at its next page, and the batch's
  end waits for its own files alone: a file saved now does not wait behind a thousand pages.

AFTER, the same scans and the same writes.
- LEFT ALONE: 407 of 429 when the pass ends, after 755 and 794 s in two runs (877 for the old build, hours earlier, so not a
  comparison). One wait of 408 and 444 s at the pass's end, past the old limit, with nothing dropped; the enrichment finds
  nothing to do (101 files before); the ledger has all 429 and no `lane_owed`.
- A FILE WRITTEN EVERY 3 s, from nothing: 95, 195, 285, 322, 388, 403, 403 and 404 of the scans with their text by the minute
  (all 429 indexed by the fifth), where it was none; launched again, 407 by the fifth minute, the ledger with all 429, no
  `lane_owed`, and the pass that follows ends `cancelled=0` and is the last.
- THE INDEX THE OLD BUILD LEFT (429 scans, 152 with their text, the enrichment owed), opened by this build under the same
  writes: 346 after one minute, 379, 390, 393, 393, 395, 397, 397 by the eighth, where it had stayed at 152; what is left
  is the longest scans, at Vision's pace. One scan's 369 pieces of text landed after four cancels: read on from its page.
- 0.26.1 AS DOWNLOADED, on that index under the same writes: 341 after one minute, 397 by the eighth.
- WHAT IT COSTS: while text is owed a pass is running, so a saved file waits for the pass's hold as it does behind any pass:
  the watcher's batches came ten and eleven events at a time, every 33 s, for as long as the backlog lasted. The old build let
  each save in at once, because it had stopped doing the work. Cancelling a pass that only waits for the lane as soon as an
  event comes was not done: a pass begun again is a walk of every file (1.3 s at 600,000), once a save.
- ScanTextTests (17) and EnrichmentTests: a cancel keeps what the lane read and queued; a discard empties it; a queue longer
  than the limit is not stuck, a read that does not come back is; a scan cut between two pages goes on from that page and
  begins again when the file was written since; one file once, a saved file ahead, the backlog's scan stepping aside; the
  text on every copy; a file cut short finished the next time and only once. The discard and the copies fail with their
  line taken out.
- ON HAN'S INDEX the 632 scans get their text from the enrichment's first walk after the update (they are candidates the
  ledger does not have), through the lane. To check there, read only: scanned PDFs with a text row,
  `SELECT count(*), sum(EXISTS (SELECT 1 FROM occurrence o JOIN chunk c ON c.id = o.chunk_id WHERE o.file_id = f.id AND
  c.kind = 0)) FROM files f WHERE f.kind = 2 AND f.name LIKE '%.pdf'` (672 and 40 on 2026-12-31).
- AND THERE, the same day, 0.26.1 installed at 8:09 with his agents writing as before (20 to 30 file changes waiting each
  time, the pass cancelled about every 40 s, about 680,000 files walked each time): 40 with text at the update, 56 after two
  minutes, 73 after nine, 88 after twelve, 421 after fourteen, 631 after eighteen, and `lane_owed` cleared. The 41 others are
  in the ledger as read: nothing on them to read (22 of 429 in the test's folder). The slow ten minutes were not a wait:
  sampled across a cancel, the lane's thread was inside Vision's recognition for 85% of the samples and drawing a page for
  12%, and four of the scans hold 239 to 362 pieces of text where the median holds 2. A scan of several hundred pages
  stands in front of the short ones behind it. Shortest first was not done: it changes which scans wait, not when the last
  one is read.

## What a new install has, and the setup text that asked for more (2026-12-31)

An agent was walked from the download to its first search by the text it is given: llms.txt and the README's Agents
section, on 0.26.1 (0.25.4 differs on this path by translated strings only).

- A NEW INSTALL HAS NO `omni` ON THE PATH AND NO HTTP SERVER, AND NEEDS NEITHER. The DMG holds Omni.app and a link to
  /Applications, nothing that runs. Four Macs on 0.26.1, none of the three asked installed by Homebrew: no `omni` on the
  PATH of any, and `/usr/local/bin` is root's on three, so Install asks for a password there. The Homebrew cask links it
  (`binary`, into `$HOMEBREW_PREFIX/bin`; read in the cask, not run: its uninstall quits the installed app). Serving is
  off until someone turns it on (`ServingController.enabled` starts false and only a click or a launch argument sets it).
  That is read in the code: none of the four Macs has preferences that were never touched, three serve and one does not.
  With both as they come, the command by its full path searches, `omni mcp` answers `initialize` in 13 ms, `tools/list`
  in 11 and a search in 424 (one run), Claude Code lists it Connected, the README's plugin connects the same command, and
  the skill of `npx skills add` and of the plugin names the full path 17 times and `omni` alone never.
- THE TEXT ASKED FOR BOTH. Step 4 of llms.txt ran `omni skill` as a bare command: exit 127, and `... && omni skill >
  ~/.claude/skills/omni-local-search/SKILL.md` leaves a file of 0 bytes behind it, which Claude Code does not list as a
  skill and which the next `ls` shows as there. Step 5 named Claude Desktop, Codex and Cursor for the command and gave
  Claude Code the HTTP address alone: `claude mcp add` answers "Added" with status 0, and `claude mcp list` "Failed to
  connect - ECONNREFUSED". The four lines of the README's block fail one by one after a DMG install: 127, 127, not
  connected, curl's 7. Controls: with a link in a folder on the PATH the bare commands run, and against an Omni that
  serves (51299 on this Mac) the README's `curl` is a 200 and the HTTP server Connected. Nothing else is in the way.
- THE TEXT NOW CARRIES ONLY WHAT RUNS AS A NEW INSTALL COMES. The full path wherever a step is run; the skill in a folder
  of its own name (`search-mac-files`, as the app's sheet, the plugin and `npx skills` have it: Claude Code names a skill
  by its folder, so the old text made a second one, `omni-local-search`); Claude Code on the command, `claude mcp add
  --scope user omni -- .../omni mcp` (without the scope it is added for one project: a second project lists no server);
  HTTP a step of its own behind a check, `curl -s 127.0.0.1:51234/health`. The README, the agents guide, the home
  page's MCP line and the help page's answer on connecting a client say the same. `npx skills add` asks which agents and cancels without a terminal
  (`SKILLS_PROMPT_REQUIRES_TTY`, status 1); with `--agent claude-code -y` it runs, and the README says so.
- THE CHECK: `python3 Tools/site/llms-probe.py <new dir> [llms.txt]` runs every command in backticks of the setup steps
  in a shell with no profile, `~` and the clients' configuration in the scratch dir. The text as published: 2 failed. The
  text now: 0. So a step names no command that does not run as it stands (`omni skill` is "its `skill` command" there).
  And an agent given each text and nothing else, one episode each (Sonnet, the same rules, a scratch home): the
  published one ran 10 commands, one failed (127), the empty SKILL.md stood until it ran the full path, its HTTP server
  failed and it found the command form by itself; the new one ran 7, none failed but the two checks that answer no.
- NOT DONE, AND NOT MEASURED. `omni` waits 60 s and says "still loading (try again in a minute) or a version without
  the command line (update Omni)" when Omni runs and has no socket. A first run that was not finished is that too (the
  socket opens when a model is attached), and the text says so now; the command does not. Seen from the command's side
  only, with a home that has no socket: no copy was driven through a first run. Settings > Serving > MCP gives Claude Code
  the HTTP line, under "The server is stopped" when it is, and not the command. The search of step 3 covers linked Macs
  before the text has said there are any (both agents remarked on it).
