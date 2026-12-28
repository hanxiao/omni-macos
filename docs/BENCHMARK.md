# The benchmark, from the claims down

What each measurement is for, what a cell of it holds, and whether a reader is served better by a table or a plot. The
suite (`bench-v12`, Sources/OmniKit/Paper) records exactly this: one run of `omni benchmark` on a Mac gives every number and
every raw sample below. What is not on this list is not measured.

Rules used to decide:

- An experiment answers a claim about Omni's design. One that only tells two Macs apart, or that comes out the same on all
  of them, is not run on every Mac.
- A mechanism is shown with and without it, in the unit the user feels (milliseconds, seconds), not as a percentage alone.
- A cell holds the statistic that carries the information: p50 / p95 at rest, where the tail is close; the median and the
  longest wait under load, where the tail is the point.
- A distribution, a crossing or a course over time is a plot. A number a reader will look up is a table.
- A size that does not fit a Mac's memory is a dash by rule (twice the measured peak), never by the state of the moment.

## On every Mac (v5.1 Nano)

| Claim | Measured | Cell | Form |
| --- | --- | --- | --- |
| Every kind is indexed on the device | a first pass over a folder of each kind, a new index each time | text tokens/s; images/s; audio and video, seconds of it indexed in one | table, with the queries |
| A search takes milliseconds | filename, text (encoding apart), identifier, find similar, image, audio, video, on 0.95M chunks | p50 / p95, ms | table |
| Indexing yields to a search | a search 180 ms after a keystroke while new files of every kind are indexed: passes submitted whole, a few layers at a time, that and shaping, no indexer | 300 waits an arm; indexing files/s of each arm | plot: cumulative share of searches against wait, one panel a Mac |
| A bulk change does not freeze the search | a search every 50 ms while files are rewritten, deleted, a folder or a kind removed, space reclaimed; the delete again without slices | seconds the change takes / longest wait, ms | table; the slices also a row of the mechanism table |
| Each chunk is embedded once | one edit saved, reuse on and off | p50, ms, with / without | row of the mechanism table |
| The funnel's upkeep pays | score bound and idle fold on the one-bit funnel, on and off | p50, ms, with / without | rows of the mechanism table |
| The one-bit scan wins past a size the GPU's width sets | exact scan against funnel, 125k to 1M chunks, 2M from 32 GB | p50, ms, both | plot: speedup against chunks, a line a Mac, crossing 1 |
| One setting bounds the memory | every kind indexed while searching at 0, 1, 2 and 3 GB of headroom | at rest, peak, allowed (the sum of the limits the setting gives), mapped, MB; files/s | plot: peak above rest against the setting, a line a Mac, under the line allowed; the timeline of the smallest Mac beside it |
| The engine can leave the GPU | the same work on the GPU and on the Neural Engine: text, images, a search beside indexing, another app drawing 60 frames a second | tokens/s, images/s, W and kJ a million tokens (the whole Mac's draw less at rest), wait p50 / p95, frames missed %, Omni's own GPU time % | table, GPU / NE pairs |

Memory runs first, once the index is written: every other case leaves the allocator in pieces, and a
process at rest read 717 MB after six of them for what one that had run none held in 520. And the arms of every pair take turns, in rounds, so that another app's
half-minute falls on both. Every timed block of scans begins with a second of untimed ones: a GPU that has rested takes some 20 queries to
reach its working clock, and on an M4 Pro they were a third of the block.

## Once, on the M3 Ultra

The same on every Mac by construction, or measured on four or five Macs in earlier versions and found equal.

| Claim | Measured | Form |
| --- | --- | --- |
| Every file is found early | share of files that can be found against share of the pass, by turns and file by file (`coverage`) | plot, two lines |
| The funnel keeps the exact ranking | recall@10 against shortlist width and index size, one bit and three (`recall`, `recall_scale`) | plot |
| What the search retrieves | MRR on the labeled testbed, a step off at a time (`omni-verify eval`) | table |
| Deleting does not grow with the index; compaction, tail rows, tags, selection, operand width | `delete_cost`, `compaction`, `tail_rows`, `index_image`, `select`, `attention` | one sentence each |
| The larger encoder | the suite with v5.1 Small | rows of the accelerator table, M3 Ultra only |

## Left out, and why

- The delete without slices as a timeline: 120 against 1,576 ms is the whole story, and the row says it.
- Attention throughput against sequence length on five Macs: a property of the GPUs. One sentence remains.
- Recall and shortlist latency per Mac: recall is identical everywhere and the latencies told the Macs apart, not the codes.
- p99 at rest, the first query of a filter, a query leaning toward images, throughput per core, bulk write rate: true, and no
  claim rests on them.
- The score bound and the fold on an exact store: they serve the funnel, and there is nothing for them to save on it.

## What it takes

About 15 minutes on the M3 Ultra, 19 on an M4 Pro and 31 on a 16 GB M2 with 10 GB in swap (2026-12-27), half of the first being time any Mac takes: the pause before each search, the power
readings, the other app's frames. Loops have a time box on a slow Mac and a least number of samples. The report is 218 KB with every
sample in it.

## From a report to the paper

Every uploaded report is a text of `key=value` lines with every raw sample. `Tools/bench/fetch-reports.sh <dir>` brings them all;
the paper's repository turns the folder into its tables and plots (`data/bench.py <out> <dir>`), so no number is typed.
