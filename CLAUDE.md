# Omni - project notes

Native macOS app for semantic search over local files, powered by an in-process
MLX-Swift port of jina-embeddings-v5.1-omni (Nano by default, Small by choice; an install on v5
keeps v5 until it upgrades in Settings > Models: index.md, "v5.1").

This file is the rules and the current state. The dated findings behind them - every measurement,
every rejected option, every trap and how it was found - are in `docs/notes/` (index at the end).
Read the relevant note before changing the code it names; most "obvious improvements" in this
codebase were already measured there, and many were rejected.

## Hard constraints
- Native macOS SwiftUI app, native macOS UI idioms. No Python at runtime.
- Embeddings run in-process via MLX-Swift (mlx-swift), not via any server.
- Indexes user files (Documents/Downloads/Desktop, user-selectable).
- Text first; for non-extractable PDFs (scans) render page -> image -> omni image embedding.
- NEVER REPAIR AN INDEX BY HAND. When a real index turns out to be in a bad state, the fix goes
  into the migration or open path that SHIPS, so that every user's index repairs itself on the next
  launch. Running SQL against the machine in front of you fixes one index and leaves everybody
  else's broken - and it destroys the evidence that would have proved the shipped repair works. The
  test for a repair is that it runs on a real damaged index THROUGH the app, not that the index
  ends up healthy.
- NO REPAIR SCREEN, NO REPAIR PROMPT. Han, 2026-10-06: "repair should always be only when necessary
  and if really necessary then do it automatic and must be critically correct not sth that u need to
  ask user consent". The open path repairs what it can prove, automatically and silently; what it
  cannot prove is rebuilt from the user's files (derived state, never guessed); a transient cause
  (a lock, a volume not mounted, no disk) waits and retries. Never a screen asking the user to choose.
- ONE MIGRATION, EVERYTHING IN IT. A data-structure change that users have to migrate through is
  shipped ONCE. Write it as though there will never be another chance to change the layout: every
  optimization, every design correction, every table that should be dropped, all in the same
  migration. "Land this now and finish it in the next version" is not a schedule, it is a second
  forced migration for every user and a pile of compatibility paths for the next person to read.
  If something belongs in the new structure, it goes in before the structure ships - and if it
  turns out not to be worth doing at all, it is deleted, not deferred.
- A MIGRATION IS NOT DONE UNTIL IT IS PROVEN UNDER CHAOS, AT SPEED, AND UNDER KILL. Three things,
  all measured on a real index and not a fixture: no UX or quality regression (search digest,
  snippets and locators identical before and after), no performance regression (open, search and
  write timed against the same index with the change off), and no breakage when the migration is
  killed part-way - SIGKILL at several points, reopen, and the index must come back with zero
  failing checks and the same digest.

## Architecture
- `OmniKit` (SPM library): the engine + indexer.
  - `OmniTextEncoder`: Qwen3 text tower, retrieval LoRA merged at load, last-token pool + L2.
  - `OmniImageEncoder`: Qwen3-VL ViT + merger, feature injection (images, scanned PDFs).
  - `OmniAudioEncoder`: Qwen2.5-Omni audio tower + projector, injected into the same backbone.
  - The index beside index.sqlite: `.vecs` (vectors), `.codes` (the 1-bit scan, claimed by `codes_rows` in meta), `.rows`
    (`RowFile`: what memory needs of every passage), `.names` (file names), `.terms` (`IDIndex`: identifiers in sorted runs),
    `.enriched`. Vectors, codes and rows are mapped, not read (index.md, "What Omni holds, and what an index is on the disk").
    A new file goes into `IndexRelocation.fileNames`, or a move leaves it behind.
  - `WeightStore`: maps the weights where they lie (`ModelFile`); for HF safetensors, merges retrieval LoRA in fp32, keeps the backbone bf16
    by default (`OMNI_BACKBONE_DTYPE` / `OMNI_BACKBONE_BF16=0` for fp32) and stores the vision
    tower in fp16, the dtype it computes in (fp32 recompute for a non-finite pass).
  - Indexer: crawler + text extraction + SQLite vector store + cosine search.
  - Decks and workbooks (`.pptx`, `.xlsx`, `.numbers`) a page at a time (`OfficeDocument`): a
    slide's words at "Slide 3", a sheet cut by rows (a quarter of a chunk) with its header atop every
    piece at "Guests A12:E21"; a slide's picture beside its words (kind scan), drawn as Quick Look previews it by the
    `omni-pages` helper (Sources/OmniPages, in Contents/Helpers: WebKit wants a main thread). A
    Numbers sheet's words come from that preview. Sheets get no picture (index.md, "Decks and
    workbooks").
  - A text PDF's pages its text does not carry (no text of their own, or images over 30% of the
    page: `PDFPagePictures`) pictured beside its words, kind scan at "Page N", through the same
    embed as slides; not every page (index.md, "PDF pages as pictures").
  - A CSV or TSV stays text, cut a line at a time: a sheet's cut found its rows only at a quarter of
    a chunk, 3.6x the index time of a new CSV, and a full chunk cost 43% and found nothing more
    (index.md, "PDF pages as pictures": CSV AS TABLES).
  - Neural Engine mode (Settings > Models > Use the Neural Engine (ANE); every install starts on
    the GPU), all or nothing - nothing of Omni's on the GPU: the store's scans and the folder map on
    the CPU (`OmniCompute`), each kind moving over as its functions compile (text, then images and
    audio, then video: `NeuralEnginePhase`; a pass defers the kinds not in yet, `deferredKinds`): `ANETextBackend` /
    `ANEProgram` (the text backbone, baked, its weight file written on the Mac from the app's own
    weights; past 1,344 tokens one layer a call over that file), `ANEVisionBackend` / `ANEAudioBackend` (the towers as block programs shipped compiled,
    the weights passed in, `ANEBlocks`); the GPU towers are released in this mode.
- `Omni` (Xcode app target, generated by XcodeGen from `project.yml`).
- `omni-verify` (SPM executable): numeric validation against Python fixtures.
- `omni` (Sources/OmniCLI, embedded at Omni.app/Contents/Helpers/omni): the command line, a generic
  client of the app's MCP tools over a private socket. The MCP tools are the one interface; the
  CLI, SKILL.md and REST search filters all derive from them (docs/CLI.md). `omni mcp` is the same server
  on stdio, for Claude Desktop, and each release's `.mcpb` (`Scripts/build-mcpb.sh`).
- `OmniLink` (SPM library, Apple frameworks only): Linked Macs (docs/notes/link.md) - identity,
  pairing (commit-then-reveal code over TLS 1.3), the pinned TLS link and its messages. The app
  side is App/Link/. `linktool` is a linked Mac with no app, for testing a real one's answers.

## Verification (measured, never assumed)
- Fixtures generated by `Tools/gen_fixtures.py` from the reference model (run in the mls venv).
- Text: MLX-Swift must hit cosine >= 0.999 vs reference; token ids must match exactly.
- Image: MLX-Swift must match Python `model.py` on a test image: the fp32 tower path at cos >= 0.999,
  the shipped fp16 path at >= 0.998 against it and >= 0.999 against fp32 (VisionEncoderTests).
- Run: `swift run omni-verify <modelDir> Fixtures/text_fixtures.json`
- v5.1's media against the official PyTorch model: `Tools/gen_torch_fixtures.py` then `omni-verify
  mediaparity` (fp32 oracle: the script calls `.float()`; Small's config pins its vision tower bf16).

## Model layout (reference, on this machine)
- Snapshot: `/Volumes/han2tb/ai-models/huggingface/hub/models--jinaai--jina-embeddings-v5-omni-small-mlx/snapshots/716c5b684db3f6ba574dd9b4f6b14af3b2eb8bda`
- Needs: `model.safetensors`, `adapters/retrieval/adapter_model.safetensors`, `tokenizer.json`, `config.json`.
- Retrieval LoRA: alpha=32, r=32 -> scale 1.0, targets all 7 linear modules in `language_model`.
- Shipped weights: release `embed-weights-v1` (v5), the Hugging Face checkpoints with that merge
  applied (`omni-verify exportmerged`, metadata `omni=retrieval-lora-merged`), split into parts with
  a SHA-256 manifest; `embed-weights-v5.1`, the only one downloaded now, from the
  `jina-embeddings-v5.1-omni-<size>-retrieval-mlx` repositories (merged already), `omni_model` in its
  config.json; since 2026-12-26 packed and in two parts (`embed-weights-v5.1-packed`, made and proven by `omni-verify packmodel
  <export> <nano|small> <out>`), the audio tower a file of its own that is fetched when a folder has something to hear
  (`ModelParts`, `ModelPack`; `OMNI_WEIGHTS_URL` for a local server). A new checkpoint is a new tag, re-exported and re-proven (digest, fixtures, media
  parity), its Neural Engine text digest added to the recipes (`omni-verify anerecipe`), its lift
  measured (`gapdump`, `audiogap`, the eval), and its generation in the media keys (index.md, "v5.1").
- v5 Nano for the tests and A/B: /Volumes/han2tb/ai-models/jina-embeddings-v5-omni-nano (an upgrade
  removes Application Support/Omni/nano). v5.1 exports: /Volumes/han2tb/ai-models/omni-v5.1-export.
  Tools take the installed model from `Tools/installed-model.sh [nano|small]`.

## Build, test, measure

- Toolchain: Xcode 27.2 (Swift 6.4), `/Applications/Xcode.app`, what `xcode-select` points at and what
  release CI selects (anything but 27 fails the run). Measured equal to 26.6 on 2026-11-07 (commit
  540548b: search and OCR digests, hard-page CER, in-app OCR, eval, suite). mlx-swift is pinned
  `exact: "0.31.3"` (0.32.x is ~4 ms a decode step slower: ocr.md, "MLX 0.32").
- App: `OMNI_TEAM_ID=<team> ./Scripts/build-app.sh Release`, never a bare `xcodebuild`. Then
  `./Scripts/sync-metallib.sh`: SwiftPM does not compile Metal, so omni-verify, ocr-verify and the
  test bundle load a COPY of the app's kernels, which goes stale whenever MLX moves. "unable to spawn
  .../MetalToolchain-.../metal" after a reboot: the toolchain is mounted under a new name and the cached
  plans hold the old one; move `Intermediates.noindex/XCBuildData/*.xcbuilddata` aside, in `.build/out`
  and `.build/xcode-rel/Build`.
- Tests: `swift build --build-tests && swift test --skip-build` with `OMNI_MODEL_DIR=<small model
  snapshot>` and `OMNI_NANO_MODEL_DIR=/Volumes/han2tb/ai-models/jina-embeddings-v5-omni-nano` (v5: the
  fixtures are v5's; ANEProgramTests also with the v5.1 exports; EngineReleaseTests with `OMNI_MAPPED_MODEL_DIR=<installed v5.1 folder>`, on the internal disk) (1,409 tests). A
  `[load_safetensors] Failed to open` from the external volume is transient: re-run.
- Embedding parity: `omni-verify <modelDir> Fixtures/text_fixtures.json` (cosine >= 0.999, ids exact).
- Heavy writes vs search: `mutbench <clone>/index.sqlite --crud <update|rename|delpaths|delfolder|delfolders|
  delkind|delext|readers|diskuse|stats|idle|settle|reuseread|longfile> [n] [batch]` - one op on a fresh clone of the settled 9.7M-row
  bench index, a search every 50 ms and a browse every 250 ms throughout (index.md, "Heavy CRUD
  review"). Fresh clones are a COLD page cache; that is the case that matters. Where that index is
  not at hand: `omni-verify benchstore <new dir> [scale]` writes the benchmark's store at any scale
  (10: 9.5M rows, 19 GB, 6 min) through the store's own writes; `delfolder` then takes the folder
  by name (`/bench/t3`). An idle search's phases: `OMNI_SEARCH_TIMING=1 ... --crud idle` (a new
  query's cold gather, then `MUT_TAIL=22` for the repeats; `MUT_TOPK=120` asks what the list asks;
  `MUT_FOLDER=<folder>` scopes the probe; `MUT_NOPROBE=1` runs the op with nothing else on the queue;
  index.md, "The gather on cold pages"). `MUT_DEAD_BUDGET=<n>` collects tombstones past n, to time
  a collection without writing 5% of the index first.
- The benchmark (Settings > Performance > Benchmark, shown in developer mode only: five clicks on the
  logo in About Omni, where the tenth is an easter egg; its upload is opt-in; testing.md, "The benchmark"): `omni-verify bench
  <nano model> [--scale 0.05]` runs the same suite headless on generated data. Run the scaled smoke
  first; a full run is minutes on a wide Mac and longer on a small one. Suite `bench-v12`, designed from the paper's claims (docs/BENCHMARK.md: read it before adding a row): it ends with every case
  measured on any Mac, and an interrupted run goes on (`--state <dir>`). From a terminal `omni benchmark [--share]`, and `omni upgrade`
  before it. All the Macs' reports in one go: `Tools/bench/fetch-reports.sh <dir>` (the worker's KV, 30 days).
- Search QUALITY: `omni-verify evalbed /Volumes/han2tb/omni-eval-2` once, then `omni-verify eval <model>
  /Volumes/han2tb/omni-eval-2 [--json out] [--tag t]` - 155 labeled queries through the app's
  own search, scored at the right place and the right file. Any ranking change is judged here, A/B on
  the same cached index; baselines in docs/notes/roadmap.md. `--queries Tools/eval/queries-generated.json`
  adds 315 known-item and 40 absent queries; `--ane <cache>` indexes and searches in Neural Engine mode; `--distractors ~/Documents,~/Downloads,~/Desktop` indexes
  the bed beside real documents (a real-scale yardstick; the index stays local, nothing is sent).
- Passages at real scale (index.md, "Passages at real scale"): `omni-verify passreal <model> <index
  clone>` (the served step's cost and recovery on real files), `recovercheck <model> <scratch> <files>`
  (index files fresh, recover every chunk alone), `winbench <model> <tree>` (window embedding cost).
  Scan-text reader A/B: `visionab <dir>` on `Tools/ocr/make_vision_pages.py` pages.
- What an AGENT gets (testing.md, "The agent eval"): `Tools/agenteval/serve-eval.sh <bed> <new dir>
  [app]` starts an isolated instance on the eval testbed, then `uv run Tools/agenteval/agenteval.py
  probe|load|agent --bed /Volumes/han2tb/omni-eval-2`. `probe` is the deterministic A/B for anything
  the tools answer (must agree with `omni-verify eval`); `load` is connector throughput and
  `initialize` latency under N keep-alive clients; `agent` is real CLI episodes, ~$7 for all 125.
- The setup text an agent is given (index.md, "What a new install has"): `python3 Tools/site/llms-probe.py <new dir>
  [llms.txt]` runs the commands of llms.txt's setup steps as they are written, in a shell with a new install's PATH
  (no `omni`, nothing on 51234). Current: 0 failed; the text before 2026-12-31, 2.
- The funnel's recall on real vectors: `omni-verify topreal <model> <index clone> <queries.json> <out.json>` once with
  `OMNI_QUANT_BASE=0` (exact) and once with `=1`, then `Tools/bench/recall.py <exact> <funnel>`. Current, v5.1 Nano, 510 queries of the eval over
  the 9.7M-passage bench index: 100% of the exact ten; `OMNI_CANDIDATES=480` 99.7%, `=120` 95.9% (the control).
- Search digest on the real index (a CLONE, never the live one): `omni-verify searchreal <model>
  <index>` -> v5 Nano 134b9ff183fd2f29, v5.1 Nano 09a48eb25f3f752d (its lift), p50 ~4 ms.
- The upgrade from v5 through the app, at speed and killed: `Tools/agenteval/upgrade-probe.sh <renamed app>
  <new scratch> <v5 model> <v5.1 model> <corpus> [delays]`. Two indexes row by row: `omni-verify vecdiff
  <a> <b> [--within 0.999]` (what batches together differs after a kill, so digests do too). Current,
  1,239 files: 37 s, search p90 78 ms meanwhile, no v5 media row left, 0 failing checks.
- The models' downloads, by the app's own code: `omni-verify fetchmodel <nano|small|ocr|decision> <dir>
  [stop after MB]`; stopped or killed and run again, it goes on inside the file (ReleaseDownloader).
- OCR quality gate (hard pages vs the torch oracle): `ocr-verify <ocrModel>
  /Volumes/han2tb/ai-models/jina-ocr-v1-ref-hard --greedy-only --max-new 1024 [--spec K]` and
  `... --grade-batch --batch 10 --max-new 1024`. Grade CER, not digests.
- OCR throughput/digest: `ocr-verify <ocrModel> --pdf
  /Volumes/han2tb/ai-models/jina-ocr-v1-bench/long_scan.pdf [--batch 32] [--draft K]`. Current:
  234 tok/s single, digest a35ef0f9c8fe8ad (identical at greedy `--draft 1` and every k); 595 at
  width 32 (40 s), digest f1ed744e12ae453 or a35ef0f9c8fe8ad - ramp pacing admits by elapsed time,
  so the batched digest is a near-tie variant from run to run. `--draft 0` is not greedy.
- OCR in the app: an isolated instance launched with `-omni.ocrOpen <long_scan.pdf>`,
  `-NSAppSleepDisabled YES` and `OMNI_PERF_LOG=1` logs `ocr-first-token memoryLimit=...`,
  `ocr-first-page-done`, `ocr-page-done` and `ocr-run-done`; `-omni.hangwatch YES` adds the stalls.
  Current: 44.2 s, 540 tok/s, first page 12.2 s, limit = physical RAM; main thread blocked 0.3 s
  (Raw), 0.7 s (Markdown), 1.0 s (Dual), no stall over ~170 ms.
- A new instance's first searches, one query at a time: `Tools/agenteval/cold-probe.sh <bed> <new
  scratch> <renamed app> [keepcache]` (the copy's Metal cache moved aside; every search over 120 ms
  listed). Current: 195 searches, p50 9 ms, none over 120 ms (three of ~640 ms before 2026-12-02).
- From a key in the search field to the drawn list: the perf script's `keys:<text>[|ms]`, `typed-to-drawn` in the perf log. Current: ~115 ms.
- What an open index holds at rest: `omni-verify storerest <clone>/index.sqlite`, the model alone `restmem <model>`. Current:
  841 MB at 9.7M passages (3,800 before 2026-12-26), 152 MB for Nano. The old identifiers' index taken over: `idtake <clone>/index.sqlite <words> [out]`.
- A launch, exec to the first answered search: `Tools/agenteval/launch-probe.sh <bed> <new scratch>
  <renamed app>` (the engine's own lines for it in <scratch>/stderr.log). Current: 660 ms on an
  M4 Pro (867 before 2026-12-02); a copy's first launch is left out. `MODEL=<dir> VARIANT=small`
  for Small (1,060 ms; 1,305 before), and `omni-verify firstforward <model> [text|media]` for what a
  cold process's first query, picture and sound each cost (the self-test is three of the last two).
- The app on macOS 14, 15 or 27 (testing.md, "An older macOS in a virtual machine"): `Tools/oldmac/
  review.sh <tart machine> <renamed app> <new out dir> [documents]`, its windows as that system draws
  them. The guest's GPU does not survive an indexing pass: the folder is added paused.
- Watcher queue under churn and agent load: `Tools/agenteval/drain-soak.sh <app> <new scratch> [min]
  [port]` - generated corpus, churn, four searching clients, a sentinel every 20 s; a sentinel unindexed
  after 240 s is a STALL. With `OMNI_PERF_SCRIPT="repeat:2000;block:cpu:450"` 0.18.0 parks itself.
  The main thread as agents fill today's History: `Tools/agenteval/history-probe.sh <app> <new
  scratch> [min] [clients]` (a sentinel every 20 s, the main thread sampled each minute). Current:
  2-5 s through 78,000 searches; before 2026-12-13, 211 s at 46,000 and then none.
- The folder map's places, their names and its times (ui.md, "The folder map as a map"): `omni-verify mapplaces <model>
  <index clone> <folder> <tag cache> [out.png]` (`MAPPLACES_QUIET=1`: times alone, on somebody's own folder); in the app the perf
  script's `map:<folder>` and `mapview:<zoom|at|file|hover|spin|whole>`.
- Open-vocabulary tags on the COCO photos (roadmap.md, "Image tags"): `omni-verify tagopen <model>
  /Volumes/han2tb/openclaw-backup/workspace/dataroom-image-tagging <out.json> "%@" [template...]`.
- Kernel probes (index.md, "The kernel review"): `omni-verify towerops [windows] [win] [heads] [dim]`
  (one vision attention block piece by piece), `projab [M] [hidden] [inter]` (backbone projections
  separate vs fused), `audiomem <model> <audioDir>` (MLX peak of a batched audio embed).
- Query wait under indexing (index.md, "A search between two layers"): `omni-verify querylat <model>
  <imageDir> [samples]` - typed and served queries during text and image holds, and one MLX operation against the same
  through Metal (`ungated`, `metal`: the difference is MLX's lock). Current, v5.1 Small: typed 15/17 ms (text),
  14/55 (images), 59/85 (a video segment); a first served one 44/53, 43/59 and 65/83. `QUERYLAT_ONLY=video` runs one arm.
- The Neural Engine (index.md, "The Neural Engine in the app", "... all or nothing"): `Tools/ane/
  build_nano_text.py` / `build_small_text.py` + `extract_recipe.py` (text, baked: regenerate for any new
  checkpoint, ANEProgramTests fails otherwise); `build_vision.py` / `build_audio.py --config <config>`
  (towers) and `build_text_blocks.py <nano|small>` (the long text layer): no weights inside, shipped
  as .mlmodelc. Through the engine: `omni-verify aneengine <model>
  <cache> <tagCache> <dirs...>` (parity, tags, speed, every compile and fallback with OMNI_PERF_LOG=1);
  `anevision`, `aneaudiotokens` (a tower alone), `anepar <mlmodelc> <function>` (placement, call cost);
  ANEModeTests. Energy and contention: Tools/ane/powerlog.swift (sudoless; `--stream` per second) and
  gpuhog.swift. Where the work really runs: `Tools/ane/modestress/stress.sh <run> <model> <ane cache>`
  (an isolated instance from ANE to GPU and back under indexing, UI, REST, MCP and CLI load; per phase
  its own GPU time, power by unit, footprint, every answer; `analyze.py <run>`), and `benchgoal.sh`
  / `benchcases.py` (the benchmark per arm with the same attribution, per case). The switch through the
  real UI: `Scripts/compute-unit-ui.sh` (UITests/ComputeUnitUITests on a renamed copy, its GPU per step;
  testing.md); the ANE text path one call per sequence against batched, and a waited-on batch beside
  indexing: `omni-verify anebatch <model> <cache>`. Core ML's own knobs on one function (fastPrediction,
  output backings): `anehint <mlmodelc> <function>`; one function of two builds, outputs and speed:
  `anepair <a> <b> <function>`. The mode's GPU time step by step (the app's launch order, then a
  query, picture and recording): `anegpu <model> <ane cache> [index clone] [recording]`; each Apple
  framework call the indexer makes on a file: `anegpufiles <files...>`.
- Search on the CPU (Neural Engine mode): `OMNI_COMPUTE=neuralEngine omni-verify bench <nano> --only
  store_build,queries` with `OMNI_SEARCH_TIMING=1` for the phases (index.md, "Search on the CPU").
- Image or video indexing end to end on a scratch store, at a new install's memory setting: `omni-verify
  imgindex <model> <dir> [image|video] [GB]`. Current: 5.0 HD clips a second (1.7 before 2026-12-23).
- The sheet of pictures an agent's search gets (index.md, "A sheet of the pictures", "The sheet,
  after three agents used it"): `omni-verify sheet <out.jpg> [--whole] [--boxes] <pictures, PDFs or
  folders>` draws it from files (columns, sheets, tokens by tier). Which pictures stack as
  near-identical: `omni-verify picturevecs <model> <out.json> <folder>`, each file's pooled vector
  as `ResultGrouping` compares them, indexed as the app indexes.
- A pass with nothing to do (every launch, every restart of a pass): `omni-verify passbench <model>
  [files] [images|text] [passes] [upgrade]`. Current: 2.2 us a file (text), 2.5 (pictures; 14.5 before 2026-12-02),
  10-11 a picture with a model upgrade open (16 before 2026-12-23).
- A watcher backlog drained as the app drains it (index.md, "The batch that began again"): `omni-verify
  eventbench <index clone> <events> <roots> <policy file>`, under `taskpolicy -c background` for the cores macOS gives an
  app in the back; through the app, `[LOWPRI=1] Tools/agenteval/install-probe.sh <renamed app> <new scratch>`.
  Current, LOWPRI: 15 of 15 saves in the index after 0.5 s beside an install every 25 s.
- Every served surface at once beside indexing (index.md, "Every surface at once"): `Tools/agenteval/allpipes.py
  <renamed app> <new scratch> <model> <corpus> [s] [--heavy]`, model and corpus on the internal disk.
- Gone paths through the watcher (index.md, "The memory a collection kept, and the watcher batch
  that never finished"): `omni-verify gonebench <index clone> <root>[,<root>...] [n] [bridged]`,
  removeVanished and update over n gone paths with a store read every 10 ms beside them. Current,
  2.5M paths: 7.5 us a path (removeVanished), 9.0 (update); 68-80 before 2026-12-12.
- A symlink inside an indexed folder, through a real instance (issue #34): `Tools/agenteval/
  symlink-probe.sh <app> <new scratch> [port]` (`beta hits: 0` at every step; `SEED=1` has an older
  build leave rows first). The open path's scan for rows outside every folder: `mutbench --crud
  strays` with `MUT_ROOTS`, 0.16 ms median on the bench clone, 34 ms the first after a cold open.
- What ends the app, through a real instance, each on a renamed copy and a new scratch folder, a copy that died started again and
  counted (`died: 0`): `uv run Tools/agenteval/numbers-probe.py <app> <scratch>` (numbers no tool takes, to every argument a tool's
  schema calls a number and to the REST routes: index.md, "A number from outside"), `Tools/agenteval/shotdrag-probe.sh <app> <scratch>`
  (a part of a screenshot dragged at a hand's pace, issue #36), `Tools/agenteval/mapswitch-probe.sh <app> <scratch>` (a folder's kept
  map shown after another's).
- The Linked Macs map as it moves (ui.md, "A part with no middle, the map that stood aside"): `Tools/readme/linkmap.sh <new scratch>`
  (three linked copies, the Settings window at 60 frames a second, light and dark), `uv run Tools/readme/linkmap.py check <take>`
  (frames in which the drawing stands somewhere else: 0), `linkmap.py <scratch>` for the README's picture.
- Kind codes (issue #37; index.md, "The kinds a rebuild numbered as it met them"): `omni-verify kindcheck <index.sqlite>` says
  what the open's check would say of an index and what each step takes, and only reads (a live index too); `kindcheck
  <clone>/index.sqlite rehearse` also makes the repair, times it and rolls it back. Through real instances: `[KILL="0.3 0.45 0.6"]
  Tools/agenteval/kinds-probe.sh <0.26.0 or older, renamed> <renamed app> <new scratch>`: the older build damages an index two
  ways, this build opens each (and is killed part-way), then rebuilds its own. Current: both repaired in about 10 ms, the same
  shape as an index never damaged, `nothing differs`; on a copy of a real index with all 6.9 million contents renumbered, 21 s once.
- Scans' text on a Mac that never rests (index.md, "The text a cancel threw away"): `[CHURN=3] [MIN=8] [LAUNCHES=2] Tools/
  agenteval/lane-probe.sh <renamed app> <folder of scanned PDFs> <new scratch>` writes a file every CHURN seconds beside an
  instance that indexes the scans, and says each minute how many hold their page text; `CHURN=0` is the quiet control and
  `INDEX=<dir>` begins on a clone of an index an older build left owing. Current, 429 scans of which 407 have text to read:
  404 after eight minutes of such writes and 407 after a relaunch (none, and 152 for good, before 2026-12-31); left alone,
  407 when the pass ends, 755 to 794 s.
- The proofs (index.md, "The link that led out of the folder, and the invariants proved"): `cd Proofs
  && lake build` (Lean 4.36 through elan, no Mathlib, 90 s).
- The decision model (docs/DECISION.md): `decision-verify ref <build> <requests> <official answers>` (token
  ids exact, scores within the official model's own bf16-to-fp32 spread), `self <build> <requests>` (together,
  again and grown against alone), `speed <build>`, `bench <build> <prepared> --out f`. The build, requests
  and references are in `/Volumes/han2tb/ai-models/jina-decision-v1-ref`. Current on an idle M3 Ultra: a
  64-token state 85 ms, 1,024 tokens 404 ms, 2,500 tok/s past that, the next question 50 ms.
- Model-free probes for MLX regressions: `ocr-verify x --probe-qmm | --probe-gather |
  --probe-rowexact [--causal-sweep]`. Re-run them on any MLX or toolchain change.

## Principles (Han, 2026-10-14)

- REUSE THE EXISTING PIPELINE. Search, indexing, tagging: each is already tuned for its purpose. A
  new purpose improves that pipeline and its algorithms; it does not add a second one. No duplicate
  or near-duplicate logic kept in conditional branches or spread across the codebase.
- NO AD-HOC HEURISTICS OR PATTERN MATCHING, above all language-specific ones (stopword lists,
  English-only regexes, word lists per language). Use embedding-based test-time compute with the
  model we already run (https://hanxiao.io/tencent-elastic-search-ai-2026/#1).
- EVERY UI CHANGE IS SHOWN TO HAN and follows macOS Tahoe, Liquid Glass and native macOS design.
  UI text and hints are plain: no mannered prose. The UI writes the Neural Engine as "Neural Engine
  (ANE)", or "ANE" once it has been named (Han, 2026-10-23), and an embedding model by its short name,
  "v5.1-omni-nano", never "jina-embeddings-..." (Han, 2026-12-21).
- EIGHT LANGUAGES (Han, 2026-12-30): English, 简体中文, 繁體中文, 日本語, 한국어, Deutsch, Français, Español, in the app and on
  the site's home, help and benchmarks pages; Omni follows the Mac's language or the one chosen in Settings > General. A string
  someone reads is a key of `App/Localizable.xcstrings` with a comment for its translator (the rules: `App/L10n.swift`); what an
  agent, the command line or a log gets stays English in a fixed format (`Served`), and what the index stores is translated where
  it is drawn. After a change of wording: build, `Tools/i18n/catalog.py sync`, translate what `status` lists (`export`, a JDH
  session with `Tools/i18n/GLOSSARY.md`, `import`), `check` to zero, and look at that window in each language
  (`Tools/i18n/shots.sh`; the picker itself: `switch.sh`). Never identify a window, a menu or a row by its English title in code.
- WHAT IS ON THE SAME LEVEL STAYS ON ONE LINE, in Settings and everywhere else (Han, 2026-12-23): a label, its
  value, its bar and its buttons are one row, no text wraps, and vertical space is saved. What does not fit gives
  way: a path truncates in its middle and is whole in its tooltip (`PathRow`), code scrolls sideways.
- A FIX FOR AN OLDER macOS NEVER DEGRADES TAHOE (Han, 2026-10-25). Its UI design and Liquid Glass
  stay as they are: gate the fix `#unavailable(macOS 26.0)` where it can be, and compare the Tahoe
  window against the last release, side by side, before it ships.
- SEARCH HISTORY HAS NO COUNT CAP (Han, 2026-10-25). The sidebar keeps every search, typed or
  served, for as long as Settings > General > History says, "Forever" included; past 30 days it folds by month
  (Han, 2026-10-26). Anything that walks the
  history is measured at that size (`historybench:N` perf-script step), never bounded by a cap.
- DEDUP IS PART OF THE DESIGN; NEVER DISABLE IT (Han, 2026-10-14). Content dedup and chunk reuse
  (`contentDedup`, `globalChunkReuse`, `vectorsForContentKeys`) stay on in every shipped path, and a
  new path goes through them rather than around them. A test may switch something off only as a
  negative control, restored at once and named as such.
- NO THIRD-PARTY OR NEW MODELS, AND LEAN DEPENDENCIES (Han, 2026-10-20). Everything runs on the
  models Omni already ships (v5 Nano/Small, jina-ocr-v1, and since 2026-12-15, on Han's word,
  jina-decision-v1, an optional download) and Apple frameworks. A new capability is
  built from those, not by adding a model or a package; a parser or codec is written in-tree when
  it is small (the iWork reader, for one) rather than pulled in.

## Rules that keep biting

- THE BENCHMARK NEVER WAITS FOR A QUIET MACHINE (Han, 2026-10-16). No idle gaps, no "too busy / too
  hot / low power" refusals, no skip or abort on free memory or swap, no throttled exclusion: Omni
  runs beside the user's work, so it is measured there. What the machine was doing is RECORDED per
  case (other processes' CPU and GPU share, swap reads, pressure, thermal state, power, clock speed)
  and presented with the results. A case leaves a machine only when it cannot fit its physical RAM.
  Interference is controlled by design (interleaved arms, a co-running GPU load as an independent
  variable), not by waiting for it to go away.

- NO STORE-QUEUE HOLD THAT GROWS WITH THE INDEX OR WITH THE INPUT. Searches wait on the same serial
  queue as every write, so one long hold is a frozen search box. Bulk writes go through the slicers
  (`deleteFilesInSlices`, replaceMany's sub-batches, the file peel), each slice ~100 ms and warmed
  off the queue; caches over the row/slot mapping are kept incrementally, never rebuilt per write.
  A new write or maintenance path is measured with `mutbench --crud` before it ships.

- A NUMBER FROM OUTSIDE NEVER GOES THROUGH `Int(_:)`. A request, a file's header, another Mac, a typed field: `Int(x)` is a trap for
  what is not a number and for one past the range, `Int32(_:)` for a larger Int, a subscript for an index (`"top_k": 1e30` quit the
  app in the message that refused it; issue #36 was a rectangle with no middle handed to AppKit, which raises on one that is not
  finite). `Int(saturating:)`, `Int(exactly:)`, `Int32(clamping:)`, a checked index, a rectangle checked finite and not empty; JSON is
  asked `isValidJSONObject` before it is written, since its writer raises (index.md, "A number from outside").
- WHAT A VIEW HOLDS BY INDEX IS FITTED TO THE DATA IT IS DRAWN WITH. SwiftUI runs `onChange` after the body that saw the change, so
  state cleared there is drawn once against the new data: a file chosen on one folder's map was asked of a smaller one's
  (`FolderMap.Detail.fitting`). And a `Canvas` whose drawing's bounds move gets `.drawingGroup()`: its layer is as large as what is
  drawn, and its new size and its new picture can land a frame apart (ui.md, "A part with no middle, the map that stood aside").
- A CODE THAT IS STORED IS A FORMAT, AND WHAT EMPTIES ITS TABLE FILLS IT AGAIN. A kind is text 0, image 1, scan 2, video 3,
  audio 4 on every row (`StoreSchema.knownKinds`). `wipeChunks` emptied the store's kind maps and left them so, and the forced
  rebuild that followed numbered the kinds as it met them: a picture met first was written as 0, and the first open that read
  the rows from SQLite called it text (issue #37, schema v4 to 0.26.0). The wipe seeds the maps; an open rewrites such an
  index by what it can prove (`KindRepair`: the sidecar's numbering, else the files' names and the contents' order), reads
  again the files it cannot, and leaves alone what two runs do not explain (index.md, "The kinds a rebuild numbered as it
  met them").
- WHAT IS LEFT FOR THE END OF A PASS MAY WAIT FOR GOOD: ON A MAC WITH AGENTS NO PASS ENDS. A scan's and a screenshot's text is
  read on a lane beside the pass and added later; every cancel emptied that lane and left its files "to the enrichment", which
  runs when a pass ends uncancelled, and a watcher batch cancels the pass every 32 s while files are being written: 632 of
  the 672 scans on Han's index had no page text a week after the v5.1 re-read (found 2026-12-31). The lane outlives the run
  (`ScreenTextLane`: a pause holds it, a scan stops between two pages and goes on from that page, a discard empties it; what is
  read lands on every copy); stuck is one page older than the limit, never the length of the queue; a cancel after the walk
  is a cancel (`p.cancelled`); the enrichment hands scans to the lane and takes last what a cancel cut short; and a wipe
  starts the enrichment's ledger over (`EnrichLedger.startOver`). A file of the enrichment that a cancel cut short is finished
  the next time, the waiting events waiting for that one file (`Indexer.finishingOneFile`). Work that is owed says so on disk
  (`lane_owed`, `backfilled`) and is measured with files being written beside it (index.md, "The text a cancel threw away").
- A PATH IS LOOKED AT WITH `lstat`, AND ONLY ENOENT AND ENOTDIR MEAN GONE. `stat` answers for a link's
  target: the watcher walked a whole folder nobody had added, and its rows outlived the link and the
  launch (issue #34). A permission or a volume that does not answer is not a deletion
  (`Indexer.saysGone`). And no row stays outside every folder the index is for: the open path removes
  them (`AppModel.sweepStrays`).
- AN INVARIANT WITH A PROOF IS CHANGED WITH IT. `Proofs/Omni/` models the rules whose breaks no test
  reaches: the index runs' flags (RunState: `drainDeferredAfterPass`, `restartOrPark`, `startIndexing`),
  the stray scan, gone paths, slots, the tail plan, paging, the kind codes' repair (`KindRepair`). Change one of those functions and change the
  model with it; each file's head names its Swift. `StrayScan.verdict` also has a fixture to regenerate
  (Proofs/Fixtures/StrayVerdicts.lean).

- MEASURE, BACK TO BACK. This machine drifts ~25% over a long session; a number from earlier in the
  day is not a baseline. Interleave arms, repeat, and keep the GPU otherwise idle.
- POSITIVE CONTROLS. A detector that reports nothing looks exactly like one that is not running
  (hangwatch, stall logs, stress runs that never reached the list under test). Prove the probe fires.
- THE INSTRUMENT MUST NOT BLOCK WHAT IT MEASURES, AND A STALL IS READ FROM ITS STACK. A perf-log
  line written on the main thread waited 359 ms in `write` and read as the app's stall; logs go
  through one queue now (`omniLogWrite`). Hangwatch prints where the main thread was
  (`MainStackSampler`); compare stalls against the old build interleaved, never one run each.
- A NEW TOOLCHAIN OR MLX CAN CHANGE OUTPUT BY ITSELF (Swift 6.3 merged `cosf`/`sinf` and moved the
  OCR digest) AND FLIP A RACE (Xcode 26.6 lost the OCR memory-cap race every time; 26.2 never
  did). Re-run the digests AND an in-app OCR run before trusting a build from it - headless
  numbers cannot see app-only races.
- AN ISOLATED INSTANCE GETS APP NAP'D. ~30 s after launch in the background its main thread moves
  to efficiency cores (747 P / 164 E samples before, 5 P / 6,468 E after) and every UI step costs
  4-5x: a search 125 -> 650 ms with nothing else changed. Launch measured instances with
  `-NSAppSleepDisabled YES` (argument domain: process-local, never the installed app's prefs).
  Numbers taken without it only compare within one run's regime.
- ISOLATED RUNS ONLY: `-omni.dbDir`, `-omni.addedFolders` (not `-omni.roots`),
  `-omni.ephemeralUIState YES`, serving port 51399 (51299 is a real install's), `-omni.ocr.cache.dir
  <scratch>`. Never touch the user's running Omni; never activate Omni by NAME (it launches a second
  instance) - by pid. Quit every isolated instance when done (`pgrep -x Omni`), and run them under
  a footprint watchdog (`footprint -p`, kill past a cap): two left running were seen at 100 GB
  while the machine was already under jetsam pressure. Linked Macs on one Mac: `-omni.link.port`,
  `-omni.link.name`, `-omni.link.bonjour NO`. Clipboard capture under test: `-omni.clipboard.pasteboard <name>`
  (a named pasteboard; never the user's).
- NEVER TURN WI-FI OFF OR CHANGE A MAC'S NETWORK SETTINGS (Han, 2026-12-26), here or on a Mac reached from here: the
  session itself runs over it. "Offline" in a test is a process stopped or an address that does not answer.
- NEVER ANSWER A TCC OR FOLDER PROMPT FOR THE USER. Test files live outside the XCUITest runner's
  sandbox container, and UI/chaos suites drive a renamed copy (`Scripts/chaos-app.sh`,
  `io.hanxiao.omni.chaos`): by the real bundle id, `launch()` quits the user's Omni. The copy has none
  of the app's grants: its model and corpus go on the internal disk, or a removable-volume prompt
  holds it at "model 0%".
- A REAL INDEX IS BENCHMARKED ON AN APFS CLONE (`cp -c -R`) taken with the app quit; a live one
  clones inconsistent. /Volumes/han2tb/bench-index is the standing one.
- A LONG ForEach IN A List IS ONE VIEW TYPE PER ELEMENT. A `switch` or an `if` between row types
  per element makes the List visit every element before the row it diffs: the square of the rows
  per change. The History's day-or-search switch kept the main thread busy for good at 8,000 of an
  agent's searches in one day, and a file event waited minutes behind it (ui.md, "The History an
  agent filled in a day"). Put the switch inside one container; tags and row backgrounds outside it.
- @Observable NOTIFIES ON EVERY WRITE, EQUAL OR NOT. Guard writes, store derived Bools, and keep
  high-rate state out of anything the toolbar, menu bar or a row body reads (ui.md, testing.md). The
  menu bar is its own `Commands` type (inline in the App's body it re-ran the window per selection),
  and a `@State` never starts as a new object (each re-creation then reads as a changed view): ui.md,
  "Renders per step". Count renders per step (`counts[...]`) before and after any view change.
- AUDIOTOOLBOX IS READ IN SMALL CALLS. One `AVAudioFile.read` of 60 s on a silent screen-recording
  soundtrack never returned and grew a realtime-safe allocator to 31 GB (0.17.0, index.md "The
  soundtrack read that never returned"). Every read goes through `AudioSegmentReader.readFrames`.
- NO BLOCKING WORK STARTED PER EVENT ON THE SWIFT CONCURRENCY POOL. A detached task per watcher
  callback that waits on the store queue fills the pool (as wide as the Mac has cores: 32 here, 8
  on a base Air), and then no Task in the app runs: 0.17.2's MCP server took connections and never
  answered (index.md, "The deleted tree that stopped every Task"). Blocking work goes on a
  DispatchQueue, one at a time, with what arrives meanwhile merged into the next run.
- NOTHING PER SERVED REQUEST WAITS ON THE MAIN ACTOR OR A SYSTEM SERVICE. A served search awaited a
  main-actor snapshot that asked tccd for Photos authorization twice (synchronous XPC), and recorded
  its query into the observed sidebar history: under agent load every response queued behind both,
  40 searches/s and seconds-long stalls (index.md, "Served search under load"). Served work runs on
  `ServedWork`; what it reports from app state is a snapshot at most a second old; what it hands the
  UI arrives in batches.
- EVERY COPY OMNI MAKES goes through `OmniPasteboard` (the clipboard history must never record it).
- A FLAG NOTHING CAN TURN OFF IS DELETED, and a settled A/B arm is retired with its numbers recorded
  in the notes. Do not leave experiments in the shipped path.
- A KEY IS RECORDED WHEN ITS ROWS LAND, NEVER BEFORE. An unchanged file read again under a new content
  key still holds its old rows at the same date; a key recorded ahead of the batched write named those,
  and a kill in between made the old vectors the new ones for good, every check passing (14 photos of an
  upgrade; index.md, "v5.1"). `KeyLanding` for a whole file, `recordWholeFile` for one read in turns; and
  what a lane still owes is marked on disk before it is queued (`lane_owed`).
- STATE KEPT BESIDE THE INDEX IS CHECKED AGAINST IT. A long file's cursor (streams.json) outlived the
  index being wiped, and the file went on from its middle, for good (`Indexer.resumePoint`).
- A CANCEL IS NOT A PAUSE. A cancelled pass parked the index `.paused` whatever had cancelled it, and a
  restart that arrived while it wound down was dropped: nothing drained again until someone pressed
  Resume (0.18.0 on Han's Mac after an afternoon of agents; index.md, "The index that paused
  itself"). The user's Pause is `userPaused`; any other cancel ends in `restartOrPark`. A new launcher
  of an index run counts it in `runsOutstanding`, or the watchdog cannot tell its flags from leaks.
- A CANCELLED TASK MAKES `try? await Task.sleep` RETURN AT ONCE, so a polling wait inside it is
  over before it starts. A debounce `cancel()` reached a model reload this way and cut its
  one-minute indexing hold to 1.2 s (index.md, "Settings under change"). Waits that guard
  correctness use `waitUntilIndexWorkStops`; work started after a debounce runs in a fresh task.
- AN INDEX BELONGS TO THE WEIGHTS' OUTPUT, NOT TO THE WEIGHTS' FILE. The stamp named the model by
  model.safetensors' size and date, and a mismatch WIPED the index at the next launch, unasked: a
  `touch` re-embedded 5,000 files from zero. Same-space is now a stored probe vector (cosine >=
  0.999), proven from the index's own files for older stamps (index.md, "The model stamp").
- A CLOSURE WRITTEN IN A @MainActor TYPE AND CALLED OFF-MAIN TRAPS IN SWIFT 6: on entry when the
  parameter is an ObjC block or DispatchSource handler not marked Sendable, on its first nested
  stdlib closure otherwise. Callback types called off-main are `@Sendable`, or the closure is built
  in a `nonisolated` helper (makeFolderWatch). Unit tests do not run watchers or drops; the app does.
- A CANCELLED BATCH COMES BACK SMALLER, OR IT NEVER ENDS. The watcher's batch was cancelled when changes had waited
  34 s and queued again whole: looking through it took longer than that, so for 23 hours nothing was
  indexed at a core and a half (index.md, "The batch that began again"). Work that can be cut short says what it
  settled and what it still owes (`UpdateOutcome`), and an excluded folder is refused before it is looked at.
- MLX's LOCK IS HELD WHILE THE GPU WORKS, by `eval` and by an `asyncEval` of more than ten command buffers. A long
  forward goes a few layers at a time (`LayerPace`), or every search waits for all of it.
- A LOOKUP OVER MANY KEYS HOLDS THE STORE'S QUEUE BY THE CLOCK (`lookupInHolds`, 4 ms), not by a count: a count is
  as long as the Mac is slow.
- A QUERY WITH NO WARNING WAITS OUT THE WHOLE HOLD unless the holder hands over. The gate yields
  between holds; a served or linked search has no keystroke debounce to make the indexer carve ahead,
  and waited 83 / 175 ms p50 behind a text flush / an image call. A long low-priority hold passes
  `yieldToWaitingQuery` to its encoder as `yieldPoint`, called where nothing is in flight.
- A PATH THAT TURNS DEDUP OFF STILL OWES THE FILE EVERYTHING DEDUP WAS CARRYING. The re-tag
  (forceFreshEmbed) computed no content key, the screen-text lane reads text under that key, and
  every re-tagged screenshot and scan silently lost its text (index.md, "Repeated work, done").
  Test a forced re-embed for the rows it does not make: text, soundtrack, page text.
- A NEURAL ENGINE COMPILE IS ONE CORE, ONE QUEUE FOR THE WHOLE MAC, AND LINEAR IN GRAPH SIZE.
  ANECompilerService serves every process, keeps compiling after its client dies (root: only `sudo
  killall ANECompilerService` stops it), and a 12-layer graph costs 12 layers. Never bake a tower:
  block programs with the weights as inputs, compiled on first use (15.6 min -> 7 s for Nano). Never
  run two builds or probes that compile at once, and skip ct.convert's model load (it compiles).
- fp16 SUMS OVERFLOW ON AN ATTENTION SINK. Small's token 0 carries ~23,900 from layer 3 on; an
  fp16 sum of squares for its RMSNorm overflowed and the Neural Engine port read cosine 0.975. Scale
  out first (x / max|x|), on the GPU or the ANE, wherever a reduction runs in fp16.
- NEVER A COMPILED MLX GRAPH ON THE CPU IN THE APP. MLX builds a compiled graph's CPU kernels as a C++
  library at run time and dlopens it, which the hardened, signed app may not: "Could not load C++
  shared library" and the app is gone (the stamp probe's compiled B==1 forward, scoped to the CPU in
  Neural Engine mode). Tests and tools are not hardened and never see it. What runs on the CPU in
  that mode (the store's scans, the map) uses plain ops, the map its uncompiled epoch (OmniCompute).
- AN APPLE FRAMEWORK CAN USE THE GPU WHATEVER YOU ASK OF IT. Vision converted every CGImage on the
  GPU before reading it, with its request held to the Neural Engine, the GPU or the CPU alike; a
  pixel buffer drawn on the CPU uses none (index.md, "Neural Engine mode audited again"). And an
  MLX op with no device scope runs on the GPU in Neural Engine mode too (the weight file's fp32
  casts). Measure each call's GPU (`anegpu`, `anegpufiles`), do not read it off the API.
- GPU USE IS MEASURED PER PROCESS, not guessed from the code or from system power: the pid's
  `AppUsage` accumulatedGPUTime in `ioreg -l -c AGXDeviceUserClient` (what Activity Monitor reads),
  each record counted ONCE - child nodes repeat the creator line, and summing per line read 9.7 s
  for 1.35 s. System power by unit (IOReport) sees every app on the Mac.
- AN MLXArray OVER MEMORY THAT SOMETHING OWNS IS MADE WITH `MLXArray(over:keeping:)`, never with a finalizer that captures the
  owner: mlx-swift keeps what a finalizer captured for good, and every reload left the last model's files mapped (index.md, "What Omni holds").
- NEVER RUN ONE COMPILED GRAPH IN BOTH fp16 AND bf16. MLX 0.31.1 names a compiled kernel by kind
  and byte size, so both are "f2" and the second type runs the first's kernel: NaN or cosine 0.35,
  silently, across different closures of the same shape too (mlx#3427, fixed in core 0.31.2). The
  backbone's compiled graphs are bf16; the vision tower is fp16 (its fallback fp32); keep it so.
- MLX-SWIFT COMPILED FUNCTIONS DEADLOCK ACROSS THREADS when one is traced inside another while the
  inner one is called directly elsewhere (opposite lock order). OmniEngine's `run` gate is
  process-wide for that reason; do not give two embedding engines separate gates.
- XCUITest flakes at the harness level ("Timed out while synthesizing event", automation-mode
  password, locked screen). Re-run, capture the error line, and screenshot before blaming the app.

## Notes (docs/notes/)

- `ocr.md` - the jina-ocr-v1 port: oracle and grading, speculation, batched/continuous decoding,
  prefill, vision cache, memory, GPU lanes, transcript cache, serving, oMLX lessons, MLX 0.32.
- `index.md` - store and search engine: v5 content sharing, migrations under load, locks, chunking,
  resident memory, launch, write path, Photos reconcile, multi-folder scope, ignore policy grammar
  and defaults, renames, Recents, clipboard history, the 2026-10-02 speed review and media NaN,
  search while long files stream, the heavy CRUD review, file-backed exact stores, iCloud
  index-then-evict (issue #29), the 0.17.0 soundtrack read that never returned, the 0.17.2
  deleted tree that stopped every Task, exclusions, the served mask and iWork text, served search
  under load, passages (the text a hit matched), the agent surface (filters, paging, read_file),
  the text on scanned pages and the metadata migration not done, the index that paused itself
  (refused arguments, structuredContent measured and not turned on), the kernel review (fp16
  vision tower, batched image backbone, the RoPE kernel; fusion and audio measured and not done),
  the query that waited out the hold (hand-over, the engine's query cache, the ANE query encoder,
  the image chunk carved per chunk),
  repeated work done (the re-tag that dropped text, media payload keys, released contents), the
  Neural Engine measured again and in the app (programs written on the Mac, the choice, the evals),
  all or nothing (towers as block programs, compiles on first use, GPU towers released), the
  long sequences (HD video's backbone one layer a call on the baked program's weights), and the mode
  under stress (where work really runs, search on the CPU, the stand-down, the four-arm table), and the
  switch through the real UI (the label vocabulary one call at a time; the ANE text path batched,
  Small's short sequences packed, queries let in between batches), search on the CPU (native scans,
  selection and rescore; ties by file id), and the programs without their rotated copies (Nano's
  labels packed, waited-on batches let in, programs loaded from the cache: compiled forms follow the
  path), the 512-token cut measured and kept, the one-time build ready per kind, and agents' second
  searches (serving.log latency on the live app, transcripts, exact strings), and decks and workbooks
  (slides and sheets a page at a time, the slide pictures Quick Look draws, the three-arm eval), and
  PDF pages as pictures (PDF tables and CSV tables measured and not built; read_file on CRLF lines;
  the new formats through MCP, CLI and HTTP), and the served surfaces reviewed by an agent (content
  keys read as hex, dense hits' sizes, REST pages from the tool's pool, flat filters refused or read),
  and a removal cut short by a quit (owed in the index, finished at the next open), and a full
  test's findings (`in:` by a folder's name, binaries named .txt, locked PDFs, a PDF passage's own
  page, the CLI's relative paths), and the served surfaces reviewed for an agent's use (paging by
  `more`, weaker matches over the pool, linked Macs asked beside, what `read_file` cut, the CLI's
  exit codes; two builds compared only from the same start; REST's types by the tool's schema; a
  page's words for a document found by its picture), and the performance pass of 2026-12-02
  (the environment read per position handed out, `read_file`'s held documents, what did not move, the
  benchmark's store packed before its cases, the stamp's sync flushed ahead of its hold, the first
  search of a new install and Metal's compiler, the served search that drew a Numbers document,
  the screenshot marker asked of every unchanged picture, the load begun ahead of AppKit's launch,
  the eval on a generated bed and without its helper, Small on this Mac, a store of the bench
  index's size written here, the gather on cold pages, the vectors a delete keeps, the reuse
  lookup's keys warmed off the queue, a list's snippets on four connections), and the sheet of
  pictures for agents and what three of them said of it (by itself at half the results, five
  columns then several sheets, a small picture at twice its pixels, pictures stacked by the cosine
  alone; resized copies and a crop round the matched words measured and not done), and the page an
  answer is on (a PDF chunk's page picked by its share of the text, a PDF opened once a search,
  `read_file` showing a PDF page with `region`; MMLongBench-Doc), and Neural Engine mode audited
  again (the audio front end as a matmul, the weight file and the tag seed off the GPU, Vision
  handed a pixel buffer, the reload's warm-up, the stamp's probe kept across the towers' release,
  what a launch still spends, a long scan cut short that a deferred pass's content key kept short),
  and FlashRetrieve's block bounds measured on our dense vectors and not done, and PhaseGate read
  against our numbers and not done (a local LLM's decode beside indexing left to measure), and the
  memory a collection kept and the watcher batch that never finished (row tables fitted after a
  collection, tombstones collected off the queue under coverage, owed re-reads made once a process,
  a cancelled watcher batch keeping what it settled, gone paths classified in one pass), and the link
  that led out of the folder (issue #34, rows outside every folder removed at open), with what that
  review fixed and left, and the invariants proved or refuted in Lean (`Proofs/`), and v5.1 and
  the upgrade from v5 (the release, media parity against a torch oracle that was bf16, the eval, the
  lift by kind, the media campaign through the existing passes, the Neural Engine recipes by generation,
  the upgrade killed part-way, the other size, the one download transport), and the batch that began
  again (excluded trees walked, a cancelled batch queued whole, the store's queue held by a count), a search
  between two layers (MLX's lock, `LayerPace`, the token table in its file), and every surface at once, and what
  agents do with a search (this Mac's transcripts: asked again, pictures first, logs), and the upgrade on a
  Mac that never rests (the time left, a pause's carried work, videos decoded one at a time), and a file read
  to nothing (a pass takes its rows out as the watcher does; what the finished upgrades left), and a number from
  outside (what quit the app from a request, a file or another Mac; `Int(saturating:)`; the probes), and the kinds a rebuild
  numbered as it met them (issue #37: the wipe that left the kind maps empty, the repair at open by the sidecar's numbering or by
  names and order, what is read again, the proof, the cost on a real index's copy; the ledger a wipe kept), and the text a
  cancel threw away (632 of 672 scans without their page text on a real index: the lane that outlives the run, a scan read on
  from its page, stuck by the page, the cancel after the walk, one file the events wait for), and what a new install has
  for an agent (no `omni` on the PATH from the DMG, HTTP off, neither needed) and the setup text checked against it.
- `ui.md` - native look and behaviour: search field chips, folder browser and columns, toolbar by
  mode, Liquid Glass, scroll edge, menus, settings, OCR workspace panes, drag-out, packages surveyed
  and rejected, macOS 14/15 toolbar, site, the shortcuts window and Finder folder names, Shortcuts,
  Siri and Services (App Intents), a long book opened at its page (#26), Settings within the screen (#30),
  Preview made to run the passage's search, a passage opened at its own words (#26, #32, #31), and
  the sidebar squeezed by the columns on macOS 15 (#31; the header's layout loop), the search field
  squeezed by the centre item and Preview searching other words (#31, #32; `omni-verify pagephrase`),
  search history without a cap (`historybench`, history.json), and renders per step (`counts[...]` on
  each perf-script line: the menu bar out of the App's body, a flag per sidebar row, the pie in whole
  percent), and a first-run review checked claim by claim (row icons in QuickLook's icon mode, chips
  from pasted qualifiers, the label cache's own slice, the 1,280 x 800 first window, the OCR find bar
  as a top bar; the slow first query that was the review's own harness), and the second review (the
  results footer frozen by the always-equal list, Close Document as `reset()`, sidebar rows marked only
  for the exact scope, `in:` by the sidebar's name, a linked Mac's row icon, the storage row polled),
  and the third (the Settings window kept on screen when a taller pane grows it), and the fixes
  reviewed before release (the word at the caret, plain-query spaces, word breaks, a row marked on Back),
  and a full test of the candidate (quit with a sheet open, the header's scroll edge, history scopes,
  the paused mark, the OCR rail and find, the search text in dark mode), and developer mode with the
  benchmark behind it (five clicks on the About logo; the upload opt-in), and the design pass of
  2026-12-02, and a second reader with macOS 14, 15 and 27 in virtual machines (About as a panel,
  the find bar and Back/Forward before Tahoe, the Shortcuts window in three columns, the Link
  sheet's list on Tahoe; what was left for Han), and the History an agent filled in a day (one view
  type per List element, the served keys taken out of the property while they change), and the models on
  the first-run screen and in Settings (short names, one download view, the size as two cards), and the
  review of 2026-12-22 (macOS 27's sidebar, one selection for every list, similar files that were called copies,
  dates as typed), and the transcription's edge under the toolbar on macOS 27, and one line for what is on one
  level (`PathRow`, bars in their rows), and the folder map as a map (land, places named by the model), and a part
  of a screenshot as a picture with the file menu, and a part with no middle (issue #36), the Linked Macs map that stood
  aside for a frame, a map held from the folder before and the map's fine steps kept by cell.
- `testing.md` - UI tests and their traps, chaos suites, perf tour, hangwatch and the main-thread
  stall investigations, the agent eval, and two traps in driving a copy as a new user (preferences
  outside `CFFIXED_USER_HOME`, a driver that waits on the main queue), bench-v11 and v12 (a query timed without its encoding), and the README's
  pictures (`Tools/readme/demo-home.sh`, `shots.sh`, `clips.sh`: a home of public material, each window as the
  window server draws it, light and dark), and the suite on a Mac that is not the bench Mac (two
  tests that failed for the Mac, not the tree), and an older macOS in a virtual machine
  (`Tools/oldmac/review.sh`; the guest's GPU and an indexing pass; a sheet is not in its window's
  picture: `shotwin:sheet`), and a copy that died (AppKit's alert at its next launch) and what a take shows.
- `link.md` - Linked Macs: pairing, the TLS link, search across Macs, the measurements and the
  security checks against a real app, and a picture each Mac embeds with its own model (what goes to
  which Omni, older ones too, run pair by pair), and on more than one network (the addresses kept, what an
  unknown Mac gets, Allow from Other Networks; `-omni.link.elsewhere YES` in a test), and a linked Mac's
  clipboard (a grant of its own, windows only) and screenshot timeline, and through another Mac (one carries the
  connection of two others and cannot read it; linked with a code or without; one sheet for several; the way that measures best; the
  direct Wi-Fi link and what it costs; the map in Settings).
- Also: `docs/BENCHMARK.md` (what each measurement is for, its cell, table or plot), `docs/OCR.md` (the OCR port's design and numbers), `docs/DECISION.md` (jina-decision-v1: the
  port, its quantization, speed, the Neural Engine, serving), `docs/schema-v5.md`, `docs/clipboard.md`,
  `docs/CLI.md` (the command line, its socket, and why `omni` never `open`s a running app).

## Signing (no Apple creds in the repo - it is public)
- Local: `export OMNI_TEAM_ID=<10-char team>` before `xcodegen generate` (project.yml reads it).
- CI: Team ID is the `APPLE_TEAM_ID` secret; cert/notary/deploy creds are GitHub Actions secrets
  (DEVELOPER_ID_P12, DEVELOPER_ID_P12_PASSWORD, AC_APPLE_ID, AC_PASSWORD, SITE_TOKEN).
- notarize.sh takes AC_* creds from env (no keychain profile) so the self-hosted runner works.

## Releases
- PATCH by default. `gh workflow run release.yml -f version=<x.y.Z+1>` unless Han asks for a minor
  or major bump in that message. 0.9.0 and 0.10.0 were cut as minors on my own judgement about
  "scope"; that call is his, not mine.
- Push BEFORE triggering: the workflow builds from the remote, and the previous release's version
  bump commit means a local push can be rejected right as the run starts, which builds the wrong
  tree. Rebase, push, then trigger.

## Commit identity
- Commits are ALWAYS authored by Han Xiao <han.xiao@jina.ai>. Never omni-ci, never
  github-actions[bot], never any other bot identity - in this repo or any other on this machine.
  The global ~/.gitconfig was set to omni-ci until 2026-07-27, which misattributed 403 commits;
  history was rewritten and both CI workflows now commit under the owner's name.
- Local commits are SSH-signed (gpg.format=ssh, key ~/.ssh/id_ed25519.pub). Verify with
  `git log --format='%h %an %G?'` - expect G, not N.

## Style
- Site (site/omni): the hero is one short line, on the homepage and in the README (Han, 2026-12-23). Keep the
  homepage Features section lean - exactly 4 cards. After an edit run
  `python3 Tools/site/build.py`, commit, push, `gh workflow run site.yml`. The home, help and benchmarks pages are built in
  seven more languages at `/omni/<code>/` from `Tools/site/i18n/<code>.json` (a page is the English page with its units
  exchanged: `Tools/site/i18n.py`). After an English edit: `build.py --missing <code> <out.json>`, translate, `--validate`,
  `--merge`, and `build.py` must exit 0 (it fails while a unit lacks a translation). The workflows pass `--draft`: a release
  never waits for a translation, and such a sentence is English on those pages until it has one. Its recordings of the app come from
  `Tools/readme/clips.sh`, never from a real index (ui.md, "hanxiao.io/omni"). The films: `Tools/video/series/README.md`,
  their pages from `Tools/site/films.json`; a number a film says changes in the film, the README and the site together.
- What an agent is told to run (site/omni/llms.txt, the README's Agents section, the agents guide) runs on a new install as
  it stands: `omni` by its full path, MCP as `omni mcp` on stdio, HTTP named as off until it is turned on. After an edit:
  `Tools/site/llms-probe.py`.
- No emojis, no em dashes. Lean commits and docs. License is Apache 2.0.
