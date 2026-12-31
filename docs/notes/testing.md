# Testing, chaos runs and UI responsiveness

Moved out of CLAUDE.md on 2026-10-03, section text unchanged except where marked SUPERSEDED or
UPDATED. Dated findings, measurements and rejected options: read the section before touching
the code it names.

## Chaos testing the UI (2026-09-11, Tools: /tmp/chaos/drive.py pattern)

A seeded randomised driver (PyObjC `CGEvent`) against a `-omni.hangwatch YES` build. Destructive
actions are blacklisted deliberately: no Cmd-Delete (trashes files), no Cmd-D, no Cmd-O /
Cmd-Shift-O (a modal file panel blocks the event tap and wedges the run), no right-clicks (the
context menus carry "Remove from Omni"), no Settings. Seed the RNG so a finding replays.

FOUND AND FIXED - a hard crash, `OCRBatched.swift` `decodeContinuous`:
`Fatal error: Unexpectedly found nil while implicitly unwrapping an Optional value`, stack
`closure #8 in decodeContinuous` inside `Collection.map`. Admission is lazy - `nextPage` walks
forward one row per decode step - so an early exit (Cmd-. through `shouldContinue`, or every row
vacating) leaves `[nextPage, n)` never prepared. The trailing `map` then ran over ALL n pages and
force-unwrapped `pages[p].prep.grid` on a page that has no `prep`. Exactly the hazard the comment
on `ensurePrepared` already warns about, 190 lines further down. Two parts to the fix: `prep?.grid
?? (0, 0)`, and marking those pages `.cancelled` - `stopped` defaults to `.cap`, so a page that
never started was reporting as one that ran to the token cap. Reproduced with seed 4242, verified
fixed on the same seed and on seed 777 with two documents.

FOUND, NOT FIXED - AppKit logs "Application performed a reentrant operation in its NSTableView
delegate. This warning will become an assert in the future." Deterministic on seed 1337 in SEARCH
mode: clean at 110 and 165 actions, fires at 188 and 220 (confirmed on four separate clean
processes). The site is NOT isolated. Three hypotheses were tested and all disproved: rapid
history-row selection, a Quick Look storm, and a back/forward storm with a sidebar row selected.
Deferring the three `selection = nil` writes in `Sidebar.swift` out of their `onChange` handlers
did NOT silence it either, so that change was reverted rather than left in as a speculative fix.
Two traps for whoever picks this up: AppKit logs the warning ONCE PER PROCESS, so any repro attempt
needs a fresh launch or it silently proves nothing; and it does not reproduce under lldb at all
(it is timing-dependent), while a breakpoint on `NSLog` never fires because the warning goes
through `os_log`.

Main-thread stalls over 250 ms, with the index live: 5-6 per 220 search actions, worst 396-440 ms;
3 per 200 OCR actions. Consistent with the known remaining SwiftUI/CoreText cost. SUPERSEDED: a
day later the same tour measured ZERO blocks over 250 ms (see "UI tests").

## UI tests (UITests/, Scripts/ui-test.sh)
- `-omni.hangwatch YES` DID NOTHING FOR AN UNKNOWN STRETCH, and the stall figures quoted in this
  file came from it. It was started from a `.task` on the window's content that never ran: a probe
  as the first statement of that task - writing unconditionally to stderr, then to a file - produced
  nothing across repeated launches, while sibling `.task` modifiers in the SAME chain
  (`-omni.ocrOpen`, `-omni.query`) fire every time. The break predates 2026-09-12: `9b1e589` has the
  identical `.task { ocrOpen } / .frame / .task { hangwatch }` shape. It now starts from
  `applicationDidFinishLaunching`, which is guaranteed to run, and takes `-omni.hangwatchFile
  <path>` because under XCUITest the app's stderr goes into the test bundle and cannot be read from
  a shell.
- ALWAYS RUN THE POSITIVE CONTROL. A detector reporting nothing looks exactly like one that is not
  firing - which is how "0 stalls" was nearly reported off the dead instrument. Drop the threshold
  (`-omni.hangwatchMs 30`) and check it produces hundreds of lines before believing a zero at 250.
- MEASURED 2026-09-12, cross-view tour under index churn (sidebar, browse roots, gallery/list,
  enclosing folder, back/forward, search, OCR in and out, Settings), and again inside a full chaos
  run: ZERO main-thread blocks over 250 ms. Positive control at 30 ms on the same build: 457 blocks,
  worst 179 ms. So the app does not stall; the driver failures below are the harness.
- THE CHAOS SUITE IS FLAKY AND IT IS NOT A REGRESSION. It fails perhaps half the time with "Failed
  to synthesize event: Timed out while synthesizing event", "window was gone at the end", or
  "Application has not loaded accessibility" on a back-to-back launch. Checked rather than assumed:
  a worktree at `9b1e589` - before any of the 2026-09-12 work - fails the same suite with the same
  "window was gone at the end". Re-run before believing a red, and capture the error line.
- CMD-W IS AMBIGUOUS IN A CHAOS LOOP. It closes the FRONT window, so a Settings round whose
  Cmd-comma did not land hides the MAIN window instead, every later round drives nothing, and the
  run ends blaming the app. Close conditionally on a second window actually existing.
- `activate()` IS NOT A REOPEN. Closing the window hides it (close-to-hide), and
  `applicationShouldHandleReopen` fires for a Dock click, Spotlight and `open -a` - not for
  Cmd-Tab or `XCUIApplication.activate()`. That is the same as Chrome with its last window closed.
  A test asserting the window returns after `activate()` is testing a path no user takes.
- THE HANDOFF TESTS TAKE THEIR QUERY FROM A LAUNCH SEAM (`-omni.query`), not from typing. XCUITest
  could not get text into the toolbar's `.searchable` field in that suite - exists / enabled /
  hittable all true, `typeText` lands nowhere - so all three selection tests SKIPPED for a session
  while looking like coverage. The seam goes through `applyParsedQuery`, the same door a typed
  query uses, so chips, qualifier bar and store filter are built exactly as they would be.
- CHAOS DOES TYPE, AND THIS WAS CHECKED RATHER THAN ASSUMED. The suspicion that `ChaosUITests` had
  never typed either (it only asserted the app was alive) is WRONG: with an assertion on the
  field's value it reports `field="porsche"` and passes. Anything that suite says about search is
  therefore about search.
- BOTH UI SUITES FLAKE, at the XCUITest level rather than the app's. Chaos fails ~1 run in 2 with
  "Failed to synthesize event: Timed out while synthesizing event" mid-loop; the handoff suite was
  seen failing once in three full-suite runs while passing in isolation and on the next full run.
  Re-run before believing a red, and CAPTURE THE ERROR LINE when you do - a filtered grep that
  keeps only "Test Case ... failed" throws away the one piece of evidence that would say whether it
  was the synthesizer or the app.
- ASSERT THE SELECTION COUNT, NOT THAT THE WORKSPACE OPENED. `Transcribe.title` renders
  "Transcribe 3 Items", so the File menu item's title is a readable statement of what the app
  thinks is selected. Asserting only "did OCR mode open" passes with ONE row selected, which is how
  a three-row test would have gone green while selecting one.
- THE RESULTS LIST HAS NO ARROW-KEY SELECTION. It is a ScrollView of custom rows, not a `List`; its
  only key handler is Return. Click selects, Cmd-click toggles, Shift-click extends - Finder's
  modifiers, but no keyboard range. A test using shift-down to build a run selects nothing.
- A MODIFIED CLICK IS `XCUIElement.perform(withKeyModifiers:)`, and it is main-actor isolated, so
  the test method needs `@MainActor` (not the whole class - that makes `setUpWithError` fight the
  isolated stored properties). A chord sent straight after one intermittently times out in the
  event synthesizer; settle ~0.7 s first.
- `Scripts/ui-test.sh` PROBED THE LEGACY OCR PATH (`Omni/ocr/*`) long after the weights moved to
  `Omni/jina-ocr-v1-<slug>`, so it printed "OCR model not installed" on every machine that had it.
- XCUITest, not synthetic events. `./Scripts/ui-test.sh [Class[/test]]` - never a bare
  `xcodebuild test`, same SE-0482 tokenizers artifact reason as Scripts/build-app.sh.
- CGEvent key PRESSES from an external tool (cliclick `kp:`) never reach the app; typed TEXT does.
  A harness built on them proves nothing about Space/Return/Escape - that is why these exist.
- The runner is SANDBOXED: `.applicationSupportDirectory` inside it resolves to
  `~/Library/Containers/io.hanxiao.omni.uitests.xctrunner/Data/...`, so a filesystem check made in
  a test looks in the wrong place and skips every run while appearing to pass. Ask the APP (it
  draws `ocr.needsmodel` when the optional model is absent).
- `.accessibilityIdentifier` on a container OVERRIDES its children. An id on the tab strip made
  every tab answer to the strip's id and none to its own.
- `-omni.forceOnboarding YES` puts the app on the first-run screen on a machine that already has
  the model. A fresh `HOME` does NOT work for this: `.applicationSupportDirectory` resolves from
  the user record, not the environment, so the app finds the real install and the real defaults.
- `-omni.ocrOpen <path>[:<path>]` opens documents in the OCR workspace; launch arguments land in
  NSUserDefaults' ARGUMENT domain, so a run cannot touch the real index, roots or settings.
- "Timed out while enabling automation mode" = a stale OmniUITests-Runner, the display asleep, or
  - most often - THE PASSWORD PROMPT WENT UNANSWERED. The three look identical from the log. Tell
  them apart by SCREENSHOTTING while the runner waits: the dialog reads "XCTest is trying to Enable
  UI Automation. Enter the password for the user ...". The runner gives up 60 SECONDS after putting
  it up, so there is no way to wait it out and `Scripts/automation-window.sh` cannot be made to
  wait longer - the holder is already dead by then. An unattended UI run therefore has to be
  STARTED while somebody can type, and a job queued after the window closes fails on the harness,
  not on the app.
- THE WINDOW HAS NO TEN-HOUR CAP. That was written here after a 600-minute hold expired, and 600
  was just the number passed. The deadline is the script's argument: 1500 minutes holds 1500. To
  cover a whole day from one password, hold it with a command that outlives the work and detach:
  `nohup ./Scripts/automation-window.sh 1500 sleep 86400 >/tmp/omni-auto.log 2>&1 & disown` - then
  every later `xcodebuild test` finds `/var/db/com.apple.dt.automationmode/automation-enabled`
  already there and never re-authenticates. `touch /tmp/omni-automation-window.release` ends it.

## UI responsiveness (App/OmniApp.swift HangWatch)
- APP NAP (2026-10-03). An isolated instance launched from the shell is a background app, and ~30 s
  in macOS naps it: the main thread moves to efficiency cores (747 P / 164 E samples before, 5 P /
  6,468 E after, Time Profiler's core column) and every UI step costs 4-5x - a search 125 -> 650 ms
  with nothing in the app changing, which read as "the 9th search is slow", then as "it gets slow
  after 30 s". `-NSAppSleepDisabled YES` on the command line keeps it awake (argument domain, so the
  installed app's prefs are untouched): 16 searches at ~125 ms flat. It also explains numbers that
  "drifted" across a sitting - the same HEAD binary read 2.8 s and 13 s of OCR-run stalls on one
  afternoon. Interleaved A/Bs stay valid within one regime; absolute numbers need the flag.
- `-omni.hangwatch YES [-omni.hangwatchMs N]` reports how long the MAIN THREAD was unresponsive.
  A timer on the main run loop only fires when the thread is free, so the gap between firings is
  the block. This is how "feels laggy" becomes a number; N defaults to 250 ms.
- AND WHERE IT WAS (2026-10-20, `MainStackSampler`). A one-off 886 ms stall in a ten-minute stress
  run, 26% CPU, could be neither profiled after the fact nor seen by a CPU profiler (a wait is not
  CPU). While hangwatch runs, a watcher thread now suspends the main thread every 10 ms once it has
  missed half a threshold of beats, reads its frame-pointer chain (nothing allocated or locked while
  it is suspended) and the stall line carries the heaviest path and the functions the samples ended
  in. Positive control, `block:cpu:500` and `block:wait:600` perf-script steps: 36 of 36 samples in
  `PerfScript.blockSpinning`, 47 of 47 in `blockWaiting` -> `semaphore_wait_trap`. A stall line
  names the perf-script step it fell in (`... in type:boat engine repair`), and `HANG_MS=150
  Tools/agenteval/ui-stress.sh` lowers the bar. What it found is under "UI stress" below.
- DRIVE THE UI FROM THE LIVE WINDOW FRAME, never hardcoded screen coordinates. The window moves
  between launches: a whole round of measurements was taken with the toolbar clicks landing at
  y=155 while the window started at y=249, so every "interaction" phase measured an app that was
  never clicked, and read as 0 stalls. Get it from System Events
  (`get {position, size} of window 1`) each run and add offsets.
- And RAISE the window: an occluded window does far less work, so decode-phase stall counts are
  not comparable between a raised and an unraised run. An early "79 stalls -> 1" claim here was
  that confound; the controlled A/B with the window visible in both is 2 stalls -> 1.
- THE SHARE ITEM REBUILT THE WHOLE TRANSCRIPT. `TranscriptFile(markdown:)` took a String, so the
  toolbar concatenated every page each time it was rebuilt. It takes a closure now, so the
  document is only produced when a share actually happens. Found by sampling, not by guessing.
- THE VIEW-MODE PICKER NEEDS A FIXED WIDTH. An `NSSegmentedControl` recomputes
  `intrinsicContentSize` through the constraint system on every toolbar re-layout, and the
  toolbar re-lays out whenever any item changes - including the share item, whose title is the
  visible document's name. That was 10% of main-thread samples, and 41 stalls over 18 tab
  switches. `.frame(width: 132).fixedSize()` takes it to 0. Do not remove the frame.
- THE THREE INTERACTIONS IN THE OLD NOTE NO LONGER STALL. Measured on the current build with the
  run allowed to FINISH first, so decode is not in the numbers: 18 view-mode switches, 10
  thumbnail clicks and 4 OCR toggles add ZERO stalls over 120 ms (39 before, 39 after each
  phase). The earlier "about two stalls each at a median of 184 ms" is not reproducible - the
  lazy sections and the pinned picker width appear to have taken it, or it carried the
  duplicate-instance confound below.
- A LOCKED SCREEN LOOKS EXACTLY LIKE A BROKEN HARNESS. `loginwindow` becomes the frontmost
  process, the window query returns nothing and every click is refused; `caffeinate -d -i -s`
  stops sleep but not the lock. Check `first process whose frontmost is true` before concluding
  the app is at fault - twice here the answer was that the machine had simply locked.
- ASSERT WHICH APP OWNS THE FRONT WINDOW BEFORE EVERY CLICK, not once at the start. Focus is
  stolen mid-run (Slack did it here during a 95 s wait) and the clicks then land in another
  application, which measures nothing and does something unintended. `raise` by unix id, then
  check `unix id of first process whose frontmost is true` equals the pid, and ABORT on a
  mismatch. Verified to discriminate: 1603 -> our pid -> 1603 across a raise and a steal.
- WHAT REMAINS IS DECODE-PHASE AND MODEST. On the 40-page scan, one instance: ~40 stalls of
  120-200 ms, ~6.5 s of a ~57 s run. NONE exceed 250 ms, which is the threshold the earlier
  "decode 1 stall" note used - so that figure and this one agree, they were counting different
  things. Fitting blocked time against page count gives ~123 ms per page plus ~1.7 s fixed.
- THE CAUSE WAS `pages[index].tokens`, WRITTEN ON EVERY STREAM UPDATE. `Page.tokens` is read in
  exactly one place, `case .done: "\(page.tokens) tokens"`, and `settle` sets it from the final
  result - so the per-update write displayed nothing and mutated the whole `pages` array 24 times
  a second, invalidating all 40 rows of the rail. `PageThumb.body.getter` is what gave it away in
  the Instruments profile. Removing it from both stream handlers, measured with focus HELD in
  both arms and zero steals: 38/43 stalls and 5.79/6.49 s blocked before, 22/21 stalls and
  3.09/2.87 s after - 51% less main-thread blocking for two deleted lines.
- HOW IT WAS FOUND, after seven guesses failed: `xcrun xctrace record --template 'CPU Profiler'
  --attach <pid>`, then export the `cpu-profile` table and aggregate frames for the Main Thread
  row only. `sample` wedges on this binary; xctrace does not. The profile also settles two
  questions: SQLite and the ignore matcher run during an OCR run but on WORKER threads, so
  indexing is not what stalls the UI; and Instruments' own hang detector records ZERO hangs,
  because its threshold is 250 ms and nothing here exceeds that.
- WHAT THE MAIN THREAD SPENDS THE REST ON, from that profile: SwiftUI environment and attribute
  graph traversal (`find1` 562 samples, `Attribute.init` 293, `PropertyList.Tracker.value` 128,
  `EnvironmentBox.update` 78) plus AttributedString-to-NSAttributedString conversion and CoreText
  layout (`transformingAppKitAttributedForSwiftUI` 92, `NSCoreTypesetter` and `TCompositionEngine`
  147, `Text.Style.nsAttributes` 68). That is the cost of re-rendering visible transcript
  sections, and it is inherent to drawing the text.
- FIVE CANDIDATES FOR THAT PER-PAGE COST WERE MEASURED AND REJECTED BEFORE THE REAL ONE, do not
  re-try them:
  coalescing the 768 per-row main-actor hops a second into 24; publishing only the focused page
  at full rate; memoising `MarkdownBlock.runs` the way `parse` is (worth ~5%, inside variance);
  guarding the run-follow `scrollTo` so it fires once per page rather than every tick; and
  lowering the stream flush rate (worth ~15% of total blocked, not the 45% the percentage
  metric implied). All four code changes were reverted rather than shipped unproven.
- NEVER `tell application "Omni" to activate` IN A HARNESS. It resolves by NAME through
  LaunchServices and launches /Applications/Omni.app as a SECOND INSTANCE, so the build under
  test then competes with a whole other copy of the app for the GPU and memory. This inflated a
  whole afternoon of stall numbers: with the duplicate running a 40-page run reads 91% of the
  decode window blocked with 1000 ms maxima; with exactly one instance the same build reads
  ~40% and 207 ms. Activate by unix id instead -
  `set frontmost of (first process whose unix id is <pid>) to true` - and assert
  `pgrep -x Omni | wc -l` is 1 before believing anything.
- MEASURE TOTAL BLOCKED MILLISECONDS, NOT THE PERCENTAGE. The stall window's span depends on when
  the run happens to start and finish inside a fixed observation window, and model load varies by
  ~13 s run to run, so the same build reads 16% or 53% purely from where the run landed. Total
  blocked time is stable: ~6.8-7.4 s in every configuration tried.
- WHAT THE DECODE-PHASE STALLS ARE NOT. On the 40-page scan with one instance: ~45 stalls of
  ~150-200 ms, ~7 s total, and an IDLE app takes ZERO. Ruled out by measurement, each with a
  reproducible A/B: window visibility (hidden 51.3% against visible 50.6% - hiding a window does
  not stop SwiftUI evaluating bodies), batch width (1 / 8 / 32 all land at the same total blocked),
  main-actor hop count (coalescing 768 per-row hops a second into 24 changed nothing), and the
  stream flush rate (24 Hz against 4 Hz is worth ~15% of the total, not the 45% the percentage
  metric suggested). Both speculative fixes were reverted rather than shipped unproven.
- (Resolved 2026-10-03, below.) WHAT IS LEFT POINTING AT. ~40 pages, ~45 stalls, ~150 ms each: the shape says per-PAGE
  completion, not per-token streaming. `settle` itself is a handful of assignments, so the cost is
  the SwiftUI update its `state = .done` and final text assignment provoke, once per page. That is
  where to look next; do not re-litigate the four above.
- FIXED 2026-10-03: THE PER-PAGE STALL, AND WHAT IT WAS. Each finished or followed page cost
  ~150-350 ms of main thread on a quiet machine, and 1-2 s per jump once the window was in front
  and the GPU busy. Four causes, each found by counting what ran inside a stall (`UIProbe.count` in
  the bodies, hangwatch prints the tallies per stall) and `Self._printChanges()`, not by profile
  shape alone - the profile only ever said "layout and CoreAnimation commit":
  - A FINISHED SOURCE PAGE WAS ONE SwiftUI `Text`. Offscreen harness, the 151-line table page, three
    sections the way a follow jump builds them: one `Text` each ~760 ms, one `Text` per line ~170,
    an `NSTextView` (TextKit 1) ~40. `textSelection` itself costs nothing there; long attributed
    text in SwiftUI does. Source sections are `SourceSection` now (non-editable `OCRSourceTextView`,
    sized in `sizeThatFits` from its layout manager, height cached per width); a streaming page is
    one for its settled lines plus one `Text` for the line being written, and the same text view
    takes the tail when the page finishes. Pixel diff against the `Text` rendering: 32 of 1.26 M
    pixels, glyph edges. TRAPS: a text system built by hand loses an unretained `NSTextStorage` and
    every section sizes to zero (verify by screenshot, not by stall counts - zero-height sections
    are fast); `sizeThatFits` is asked at an infinite width for the ideal size.
  - EVERY SECTION AND THUMBNAIL OBSERVED EVERY PAGE. Observation tracks a stored property whole, so
    `texts[id]` / `pages[id].state` made each built section, the section list and every thumbnail's
    drag payload depend on every token of every page and every thumbnail landing. Per-page
    `SectionSource` objects mirror text and state from `didSet` and the views read those.
  - THE RAIL RE-RAN ALL 40 ROWS per `pages` write: `PageThumb` took a closure and read
    `sourceURL(for:)` (all of `pages`). Equatable now, no closure, URL from its own page: ~4,500
    thumbnail bodies a run -> ~100.
  - THE WINDOW RE-RAN PER PAGE: `ContentView.ocrDrawerWanted` read `pages.isEmpty`, the OCR toolbar
    and the File menu read `pages.isEmpty` and `completedPages == 0`. Stored `hasPages` /
    `hasCompletedPages`, written when they flip: `OCRView` re-creations 229 -> 6 a run.
  Measured, 40-page scan, window visible, interleaved with HEAD (4fcd539) built the same way:
  Raw (the default) 11.8-14.5 s blocked, worst 2.2 s -> 3.0-3.3 s, worst 0.75-0.98; Markdown
  11.7-12.7 s, worst 1.4 s -> 7.3-8.4 s, worst 0.75-1.0; Dual 21.4-21.7 s, worst 3.4-3.5 s ->
  9.2-9.5 s, worst 0.85-1.0. Twelve page jumps in Dual on a finished transcript: 6.1-6.4 s of the
  session blocked -> 1.7-1.8 s. Same tok/s. The SAME HEAD binary read 2.8 s earlier in the day: an
  occluded window does far less work, so the absolute numbers only compare within one sitting.
  WITHOUT APP NAP (see "APP NAP" above), the numbers that describe a window in front - Raw 2.6-2.8 s
  blocked, worst ~415 ms -> 0.3 s, worst 140-163; Markdown 2.2 s, worst 230-314 -> 0.7-0.8 s,
  worst ~155; Dual 3.9-5.0 s, worst 440-701 -> 0.9-1.1 s, worst ~165. Nothing over ~170 ms in any
  mode, 540 tok/s in both arms. The napped figures above overstate every cost 4-5x.
  MEASURED AND NOT DONE: the readout's numeric-roll transitions (no change), the stream fade
  animation (no change), baseline vs leading grid alignment in tables (3.3 vs 3.1 ms a streamed
  update - tables stream cheaply in isolation). The Markdown pane's remaining cost is SwiftUI
  selectable text: with selection off pane-wide a run blocks ~5.2 s against ~8.4 s; finished pages
  stay selectable, the page being written no longer is (8.6-8.9 s against 10.2-11.0 s, napped).
  Prose and tables in TextKit (NSTextTable) would go further, but un-napped the pane already peaks
  at ~155 ms, so it is not worth the visual risk.
- Where it stands, measured with verified coordinates on an 11-document chaotic drop: decode 1
  stall, tab switches 0, and mode switches / thumbnail clicks / OCR toggles about two stalls each
  at a median of 184 ms, p90 242, max 296. Perceptible stutter, no freezes, nothing over 300 ms.

## Search and browse responsiveness (2026-09-23, Scripts/perf-tour.sh)
- THE TOOL: `Scripts/perf-tour.sh <corpus|-> <index> <out> [reserve]` drives
  `UITests/PerfTourUITests` (typing, gallery, list, selection, Find Similar, folder browser) in a
  RELEASE build (`OMNI_UI_CONFIG=Release`; Debug stalls are not the shipped app's) and records the
  stall log, the perf log and phys_footprint; `Scripts/perf-tour-analyze.py <out>` buckets them by phase. `-`
  tours the app's own folders; it then snapshots and restores the user's prefs around the run.
- FOR A REAL INDEX: APFS-clone it (`cp -c -R`, instant) with the app quit, and run a copy of the
  build re-signed with the Developer ID identity: that copy satisfies the installed app's designated
  requirement, so it inherits the folder and Photos grants and raises no TCC prompt (the Apple
  Development build does, and nobody may answer those for Han).
- READ THE STALLS BY WHAT RAN IN THEM. XCUITest serves every query and keystroke through the app's
  accessibility tree on the main thread: ~75 ms per keystroke with no app code in it, and 1-3 s per
  scroll on a 1,158-row folder listing (64% of the samples in accessibility). Temporary
  `UIProbe.count("body.X")` lines in view bodies attach counts to each stall; a stall with no
  bodies is the harness. A `sample` taken during the tour perturbs it enough to time XCUITest out.
- EVERY KEYSTROKE RE-RENDERED THE WINDOW: the split view, the results list, every visible row, the
  sidebar and the whole menu bar, ~60 ms a character. Causes, each fixed: `.searchable`'s binding
  and suggestions read the query from ContentView's body (now the `SearchField` modifier and
  `QuerySuggestions` view); the sidebar's `onChange(of: rawQuery)` (now `RawQueryWatcher`);
  `hasQuery`/`hasActiveSearch`/`currentSearchIsBookmarked` computed from the query and read by the
  window and the menu bar (now stored, written only on change); `@State` typing timers.
- AN @Observable PROPERTY NOTIFIES ON EVERY WRITE, EQUAL OR NOT. Unguarded no-op writes were the
  other half: `recomputeResults` (twice per search), `applyResults` on a same-query refresh,
  selection clears, `queryError = nil`, the 1.5 s index-stats tick (`assign(_:_:)`), and the
  results list's own `@State` resets. `SearchHit`/`ResultGroup`/`DiskUse.Entry` are Equatable for this.
- THE ROW'S CONTEXT MENU IS PART OF THE ROW. macOS builds it eagerly, so what the menu reads
  re-renders the row: it read `rawResults` (which changes below the threshold on nearly every
  keystroke) for a multi-selection check. `ResultsList` takes no arguments and is `.equatable()`,
  so only observation re-renders it: one list pass per result set instead of two or three.
- MEASURED AND NOT DONE: dropping `.id(resultsToken)` halves row renders per new result set (27
  instead of 54 on the real index) but only moves typing stalls 11.3 -> 9.9 s, and the id fixes a
  real scroll-position bug. Empty context menus save ~10% (12.0 -> 10.7 s): not worth lazy menus
  and their VoiceOver risk. Fetching the grouping inputs inside the search task would remove the
  second publish but costs 440-620 ms of cold vector reads before any result shows on the real
  index; grouping stays a refinement after the list is up.
- FOLDER BROWSER (fixed from reading the code, the harness cannot see them): the listing was sorted
  in `body` on every render (now `sorted` in state), the counts were applied one element at a time
  to a `@State` array, row icons hit the icon services daemon per row per render (now a per-path
  cache, keeping Downloads' own icon), each child `URL` stat'ed its path, and the 500 ms ring
  sampler walked every subfolder with nothing indexing (`mayHaveBrowseProgress`).
- NUMBERS, main-thread blocked time over the tour, same clone, back to back. Real index (2.7M
  files, indexing paused): 0.13.8 49.4 s, new 37.1 s; typing 32.2 -> 22.8 s, worst stall
  2352 -> 370 ms; Find Similar 8.1 -> 5.5 s. Scratch corpus while indexing 5.7k new files: 28.4 ->
  19.2 s; typing 12.0 -> 7.0 s, Find Similar 6.6 -> 3.2 s. Both include the harness's own cost.
- FOUND, NOT FIXED: the filename index (`LexicalIndex.rebuildIfStale`) rebuilds from scratch on
  launch whenever the store changed since it was built: ~80 s of one core on the 2.7M index, with
  filename matches absent from search until it finishes. And the first search after launch is
  2.4-3 s on that index (cold), against ~250 ms warm. UPDATED: the first search is fixed
  (0.14-0.22 s) and the rebuild no longer blocks the store queue (index.md, "Launch and the first
  search"); the rebuild's own ~80 s has not been re-measured.
  FIXED 2026-10-03, and it was worse than written: the stamp is the store's persisted mutation
  counter, so EVERY launch after a session that wrote anything rebuilt all names (59.8 s on the
  2.68M-file bench index, the channel off throughout), and nothing refreshed it during a session,
  so a file indexed after launch could not be found by name at all (shipped 0.14.5: the full name
  of a file added mid-session returned other files). Now a DIFF (`refreshIncrementally`): 1,000
  added and 500 removed in 1.39 s on the bench index, identical path set and identical ranked
  top-24 for 300 queries against a fresh build. It runs at launch, after every pass or reconcile,
  and once a minute during a long pass. Needs SQLite `contentless_delete` (3.43+); without it the
  sidecar keeps the old full-rebuild behaviour. The table layout changed, so each existing sidecar
  rebuilds once (~55 s) on the first launch of this build.
- DEV AND TEST LAUNCHES MOVED THE REAL APP'S FSEVENTS CHECKPOINT. `-omni.dbDir` in the argument
  domain changes what is read, not where `UserDefaults.set` writes, so every UI test and scratch run
  wrote `omni.fsEventId` into the user's defaults, and the installed app then resumed past changes
  it had never indexed. Now kept in memory when `-omni.dbDir` is a launch argument
  (`eventCheckpointIsShared`). Negative control: 0.13.8 on a scratch index moved it
  578500264 -> 584312543; the fix left it alone. An earlier checkpoint is the safe direction to
  repair toward: it only replays more events.

## Chaos over every surface (2026-09-23, Scripts/chaos-run.sh, UITests/FullChaosUITests)
- THE TOOL: seeded chaos over the search box, qualifier chips, the sidebar, the folder browser,
  results in both views, the OCR workspace (it opens one-page corpus files through its own panel),
  every toolbar control and the menu bar, with files added and removed under the corpus all run.
  `chaos-run.sh <corpus> <index> <out> [reserve]` records the CHAOS action trail, the stall log, the
  perf log, footprint, crash reports and the app's error/fault os_log (`/usr/bin/log`: in zsh `log`
  is a builtin and the capture silently recorded nothing), and SAMPLES THE APP whenever the trail
  goes quiet for 20 s - a stall is only written when it ends, which a real hang never does.
- READ IT WITH THE HARNESS IN MIND. XCUITest's accessibility queries run on the app's main thread:
  58-68% of the busy time during a folder-listing stall, 2.8 s + 1.2 s per keystroke over 1,156 rows.
  Anything a chaos run times has to be re-measured without it: `OMNI_PERF_SCRIPT` (App/PerfScript.
  swift) runs `browse:/view:/sidebar/search:/clear/wait:` steps in-process and logs each step's
  main-thread CPU. Sidebar toggle over that folder is ~190 ms there, not the 4 s the chaos run saw.
- FIXED, found by chaos:
  - A HANG: the results marquee published row frames through a GeometryReader preference while
    active, and in a lazy stack those values never settled - minutes in LazyStack placement with
    ResultItemFramesKey in every sample, until XCUITest gave up on the app. A click whose mouse-up
    never arrived left the marquee active. Rows now write frames with `onGeometryChange` into a
    reference (`ResultFrames`); the band is `@GestureState`, which cancellation resets.
  - `PhotoLibrary.cleanExportScratch()` listed $TMPDIR on the main thread at every launch: 2.7 s.
  - `refreshDeniedRoots` assigned `deniedRoots` every stats tick; the sidebar reads it.
  - (Superseded 2026-10-03 by `SourceSection`, see "THE PER-PAGE STALL" above.)
    OCR source pane while streaming: one Text of the whole page's highlighted source, re-measured
    and redrawn 24 times a second - main thread 93% busy on a 3,702-token page. One Text per line
    while a page runs (a fence stays whole; HTML tables have no blank lines, so paragraphs were not
    enough), one Text when it finishes: 45%. Same tok/s (362 against 364 with one Text, interleaved).
  - The OCR toolbar was `.toolbar` on the workspace body, which re-runs per streamed update, so every
    update rebuilt the platform toolbar items (~1,000 samples a minute in item layout). It is the
    `OCRToolbar` modifier now, reading only what it shows.
  - HangWatch ran its timer in the default mode only, so an open menu read as a main-thread block
    for as long as it stayed open (112 s once, main thread idle). Common modes now.
- Opening a file that is already open made a second tab over the same pages and queued them again
  (two "Invoice (4).pdf" tabs in a chaos screenshot). It now selects the open tab, as Preview does,
  and a drop naming one file twice opens it once. `-omni.ocrOpen a::b` opens a and b as two drops.
- WATCH THE SCREEN, NOT JUST THE TRAIL. A run logged 44 typed queries, clicks and scrolls over two
  minutes while screenshots showed the same frame: Help > Keyboard Shortcuts was in front, and
  `app.windows.firstMatch` is the FRONT window, so every action went there or found nothing. The
  suite now addresses the main window by title, closes other windows before each action, and fails
  unless typed queries reach the box (43 of 43 on the run after). Two more ways it lost the app:
  opening a result handed it to Preview, and Edit > Start Dictation raised a system dialog; both
  are denied now. A file panel left open by a random toolbar click made every accessibility query
  wait on the panel's remote service (413 s on one click), so only the OCR-open step opens panels.
- NOT BUGS, checked: Escape in the toolbar search field ends the search and gives up focus (native,
  Notes and Mail do it; the app's own escape handler never runs). "prevented access of index N in
  preferredHeights" follows the system's Window > Move & Resize submenu. The Security and Hang Risk
  runtime issues are framework-side or the engine gate's known, boosted inversion. Opening Settings
  is 150-190 ms; the open panel's first show waits ~0.6 s on its out-of-process service.
- A RARE HANG, FIXED BY MEASURING WHAT RESIZES: typing `-type:text porsche` in list view over results
  left the main thread 100% busy for 30 s+ in SwiftUI's lazy prefetch loop
  (`LazyLayoutViewCache.signalPrefetch` -> transaction -> placement -> prefetch), no row bodies in
  the sample. Seen twice, then not in ~690 chaos actions, so no repro to A/B. WWDC26 session 321:
  lazy-stack rows must not change size after they appear. Logging every row whose height changed
  after its first layout (`row-height-changed`, OMNI_PERF_LOG) found two that did: a row becoming a
  stack when grouping lands (the badge made the title line 61 -> 63 pt) and an image row whose tags
  arrived after the search (52 -> 61 pt, the snippet line appearing). The badge no longer adds
  height and the snippet line is always there, blank when empty: 0 rows change over 13 searches in
  list view and 9 in the gallery, against 1 and 2 with the same probe before. Ruled out on the way,
  measured: duplicate ForEach ids and width-dependent heights. The replay is
  `testTypingANegatedQualifierAfterSidebarToggles` (`OMNI_REPRO_ROUNDS` repeats it in one launch).
- OPEN: AppKit's once-per-process "layoutSubtreeIfNeeded on a view which is already being laid
  out" follows a browse step in most runs; lldb on `_NSDetectedLayoutRecursion` did not catch it.
  The rest of a streaming page's cost is window layout AppKit does for the toolbar on each change.

## What the overnight chaos run found (2026-09-30)

- A CRASH: sharing an OCR transcript (File > Share...) trapped in the main-actor isolation check.
  `TranscriptFile.markdown` is built lazily for performance, and the share machinery calls it on a
  background thread. The closure is `@MainActor` now and the export hops to the main actor. It only
  fires when a share service actually asks for the data, so 28 earlier shares had not shown it.
- THE CHAOS SUITE HAD NEVER DRIVEN THREE SURFACES, while its trail said it had:
  - sidebar rows: they matched an outline labelled 'Sidebar' (it has no label) and required
    `isHittable` (a SwiftUI sidebar row is never hittable; its text is). Found by its Recents row
    now, clicked through its text.
  - context menus: `app.menus.firstMatch` is the APPLE MENU, always in the tree. Closed, its items
    were not hittable, so every "choose from the context menu" pressed Escape - and the same lookup
    could have reached Sleep or Restart. The open menu is the one whose items have a frame, and the
    Apple menu's items are denied by name.
  - the four OCR documents it opens by path must exist in the corpus; without them the step only
    held a file panel open, which stalls every accessibility query.
- HEAP RELIEF RAN ON EVERY COVERAGE STAMP. `dropV4TablesLocked` and `buildChunkSplitLocked` put
  `releaseFreedHeap` in a `defer` at their entry, so on a v5 index, where both return at their first
  guard, every stamp walked the malloc zones: ~200 times in 15 minutes of chaos. Relief now runs
  only once a drop or a build has actually happened (8 calls in the next run, all real).
- THE CLIP COUNT LISTED THE FOLDER ON THE MAIN THREAD. `clipboardHasClips` counted files on disk,
  and the Clipboard row's context menu, which macOS builds on every sidebar render, reads it twice:
  7 ms a listing at 3,000 clips. It is a stored count now, recounted off the main thread on launch,
  on a stored clip, after Clear and retention, and whenever the folder's indexed count moves.
- CLEAR DELETED THE FOLDER AFTER RECREATING IT. The delete ran detached and the recreate on the main
  thread, so the delete usually won and capture was left on with no folder. One task, in order.
- SUGGESTIONS CARRIED DUPLICATE IDS. The list is keyed by completion, and a past search can equal a
  completion offered above it (`type:image`); SwiftUI logged "the ID type:image occurs multiple
  times". Deduplicated, first wins.
- A CHAOS RUN WITH 102 STALLS had them in one two-minute burst of back-to-back ~300 ms blocks at
  90-100% CPU, starting at a confirmed Clear. The action trail never went quiet, so the stuck
  sampler never fired and there is no stack. chaos-run.sh now also samples a burst of 8+ CPU-bound
  stalls in 10 s (`hot-<time>.txt`). The first one it caught (34 hot stalls, max 731 ms) was
  XCTest: 42% of the main thread in `XCTElementSnapshotRequest` -> `AXUIElementCopyHierarchy`, 42%
  idle in the event loop, no app frame among the heavy ones. So a hot burst in a chaos run is the
  harness until a sample shows app code; the Clear burst was most likely the same, not proven.
  The sampler names the main thread "Main Thread", not "com.apple.main-thread" - match both.
- DO NOT LAUNCH A SECOND APP WHILE A CHAOS RUN IS GOING. Its window takes focus from the suite and
  its pasteboard poll records the suite's copies; one run failed that way. Check between runs.
- THE RARE LAZY-STACK HANG (results list, `LazyLayoutViewCache.signalPrefetch`), what is now known.
  The loop is SwiftUI's run-loop observer flushing transactions that never drain
  (`GraphHost.flushTransactions` -> `runTransaction`, prefetch enqueuing the next). Seen 5 times in
  ~40 chaos runs; seed 761840 reproduces it in 1 of 5 two-minute replays, always in LIST view. The
  only app frame inside the loop is `ReportResultFrame`'s `onGeometryChange` measuring a row in the
  marquee's coordinate space, which sits OUTSIDE the scroll view, so every row's frame changes on
  every scroll and every placement; about 3.5% of the samples. Suspect, not proven.
  RULED OUT, measured: rows changing height (the probe keys on view and path and logs nothing before
  a hang); accessibility traversal in the hang samples (none).
  DOES NOT REPRODUCE IN PROCESS (2026-10-01, `OMNI_PERF_SCRIPT` with a POPULATED list): 400 result
  sets under 534 posted trackpad scroll gestures with momentum; 200 rounds of new result set,
  sidebar toggle twice, window resize, end/home, select, Settings every tenth round, with scroll
  gestures, both with and without a Swift walker reading the whole accessibility tree every 0.3 s.
  No block over one second in any of them. So whatever starts it is something only XCUITest does.
  The next experiment needs the UI harness: A/B a candidate against seed 761840 with ~15 replays an
  arm to separate 1-in-5 from 0 (~90 min; needs the automation password, drives the real cursor).
  2026-10-02: the duplicate scroll-to-top Task (the leading candidate) was removed for speed, so the
  replays now test it for free: 761840 hanging again means it was not the cause.
- A STRESS SCRIPT ON THE SCRATCH CORPUS MUST USE `score:1%`. Queries with a counter appended score
  under the default 50% threshold there, the results region shows "No results above 50%", and the
  list under test never exists. Two stress runs (150 and 200 rounds) "passed" that way before a
  screenshot showed it. Capture the window once before believing a stress result.
- THE BURST OF STALLS AFTER A CLEAR is not Clear. In process, with 60 clips browsed and then
  cleared: Clear costs 477 ms of main thread, the minute after it 283 ms in total and no block over
  100 ms. The one burst the hot sampler caught in a chaos run was XCTest's snapshot requests.
- A SEARCH COSTS ABOUT ONE SECOND OF MAIN THREAD on the scratch corpus (1694 / 1088 ms for two
  consecutive `score:1%` searches, Release). Sampled: 759 of 2162 samples in window layout, 343 of
  them `NSToolbarView layout` (the toolbar's items change with the result state), and CoreText.
  Taken down 19% on 2026-10-02: see "A RESULT SET COSTS 19% LESS" under the speed review.

## Chaos A/B for the search columns (2026-10-14)

The same seed (4242) against the build before the columns and the build with them, the renamed
copy each time, 600 s, twice and in both orders: 207/209 and 219/222 actions, 0 failures, 0
crashes in all four; stalls over 250 ms 22/22 (median 377/415 ms) and 11/13 (502/504 ms), every one
CPU-bound in both arms; footprint p50 4.8/4.5 GB and 5.0/4.7 GB with the same 20-21 GB transient
peaks. Footprint a chaos run reads is the workload's, not the build's: on one settled index with a
fixed script the columns build sat at 2.45 GB idle against 3.04 GB (three reps each, peak 2.8 vs
3.4 GB). The +25 ms a search the columns did cost was found by the perf script, not by chaos
(ui.md, "Search results in columns").

What had to change in the suite to get there:
- TEST DATA ON THE INTERNAL DISK. A renamed, ad-hoc-signed copy reading `-omni.dbDir` on
  /Volumes/han2tb raised the removable-volume privacy prompt, and the app's main thread sat in
  `open()` under `AppModel.loadIgnore()` for the whole run (stuck-0.txt), so one arm ran 8 actions.
  Corpus, base index and reserve now live in the session scratch directory.
- MENUS READ FROM ONE SNAPSHOT. A menu that closed between two live queries failed the whole run
  ("Failed to get matching snapshot ... Descendants matching type Menu"), which
  `continueAfterFailure` does not survive. `menuItemTitles` takes `snapshot()` once (main actor)
  and a menu that throws is a closed one.
- THE HEADER'S TITLES ARE VALUES. A header title is a `Text`; accessibility carries its words as
  the value, not the label, so the header step matched nothing for two runs.
- LIST STEPS GET TO THE LIST. `resultHeader` and `passages` are top-level surfaces (weights 3 and
  2) and `inResultList` takes them there the way a user would (out of the OCR workspace, as List,
  a search, "Show N weaker matches" when the matches sit under the floor); without it they ran 2
  times in 17 and tested the grid.

## The benchmark (2026-10-08, Settings > Performance > Benchmark this Mac)
- ONE benchmark. It replaced two: the public "Run benchmark" (a downloaded 300-file dataset, one
  indexing pass, files/s and tokens/s) and the hidden "Paper" suite (Option-click, about 1.9 h of
  case budgets though its UI said 25 minutes). Same runner, levers, PaperFS rules and report as the
  suite (`Sources/OmniKit/Paper/`); `omni-verify bench <modelDir> [--scale F]` runs it headless.
- EVERYTHING IS GENERATED from a seed when the button is clicked (`PaperCorpus`, `bench-corpus-2`):
  600 text files, 4,000 tiny files for the crawl, 48 PNGs, 12 WAV clips (integer synthesis), 6 MP4
  clips, and a one-million-row store of seeded vectors (`BenchStore`: 250k files, one in eight an
  image, one in 5,000 a 3,000-row file, a tenth of passages from a shared pool, eight top folders).
  The manifest hash covers every byte but the MP4s, whose container bytes the system encoder owns.
  Nothing reads the user's index or files any more: the live family (p13-p18) is gone.
- THE TABLE (`BenchTable`): Indexing, Queries, Search under load (a search every 50 ms on a copy of
  the store while one bulk change runs: rewrite 5,000 files, delete 50,000, remove a top folder,
  remove every image, reclaim), Mechanisms. The result sheet shows it; Copy and Save take the full
  report; the upload (opt-in since 2026-12-02: ui.md, "Developer mode") is `BenchUpload`: the table plus the old top-level
  throughput fields, under the collector's 8 KB limit.
- CASES DROPPED: p05 edit reuse (never emitted its result: arms renamed under it), p19 cap sweep
  (the representation no longer depends on the cap), p12 media tagging (toggled a setting nothing
  reads), p04/p06 (retired already), the live family; p03's chunk-count check (content-defined
  chunking ended the fixed grid it predicted). Recall now grids one and three bits (three is the
  shipped affine width); selection keeps only the shipped form and the primitive.
- Smoke at `--scale 0.05`: 16 cases ok in 2 min 20 s. Full run on the M3 Ultra: 677-690 s. The
  budgets sum to 4,795 s, the ceiling on any Mac; Settings quoted "10 to 80 minutes" until v9
  measured 11.4 minutes in the app here; it now says "10 to 20 minutes".
- bench-v5 (0.15.10) after the first in-app run (M3 Ultra, 0.15.9) showed two rows were wrong:
  - PER-FILE REUSE read 1.9%: its off arm turned off only the per-file cache and left the
    cross-file one on, so both arms reused every unchanged chunk (7.41 vs 7.27 ms). Both off:
    38.8 ms against 7.95 ms, 79.5% saved.
  - SHAPING read +55% on one run and -104% on the next: 120 searches an arm in sequence, so p99
    was the second-largest sample and whichever arm drew two stray 30-70 ms searches lost. Now 4
    rounds, arm order rotating, 400 an arm, and the no-ceiling arm (no row, no paper number) is
    gone: 64%, 35%, 27% over three runs, the case 73 -> 162 s.
  - Every latency row now carries its worst sample (the p50's largest run) instead of "max -".
  The collector aggregates v4 runs for every row but those two.
- bench-v6 (0.15.11), after the first three 0.15.10 uploads (M3 Ultra, M4 Pro, M4):
  - ONE-BIT MACS MEASURED A COLD CACHE under load: the write scenarios run on an APFS copy of the
    store, a new file to the page cache, and a one-bit search reads its candidates' exact vectors
    from it - idle probe 34 ms on the M4 Pro against 5.8 ms in its own query rows (forced on the M3
    Ultra: 3.8 ms, then 50-70). Every store the benchmark opens is now read through first, as the
    app does at launch (prefetchVectorFile).
  - QUERY SPIKES (one 280-360 ms query per series, M4 up to 4 s): the case searched with
    markActive: false, so the coverage stamp ran full slices underneath; it now marks activity like
    the app. The stamp's own 330 ms hold was a real app cost and is fixed (index.md, "COVERAGE STAMP").
  - DELETION ROW MISSING on the M3 Ultra: the compacting arm (0.39 s a delete at 125k, 2.4 s at
    500k) ran first and timed the case out. The shipped arm now runs first at every size, and the
    compacting arm stops at 10 deletes.
  - Scan speedup is one row per size: the top rung follows memory, so a row named by it split the
    site's table.
  - The collector builds the site table from the current version only.
- bench-v7 (0.15.12), after the first two 0.15.11 uploads (M4 Pro 48 GB, M4 16 GB):
  - THE M4 HAD NO SEARCH-UNDER-WRITES ROWS. The gate's free memory was free + inactive +
    speculative, read right after the query case warmed the million-row store: those warm pages
    are active file pages, dropped at no cost, and were not counted. The upload carries no case
    status, so the skip itself is inferred, not seen. The case's real need, measured forced to the
    replica here (debug build): footprint 3.2 GB before, 5.1 GB at its peak (sampled every 2 s), against the
    3,552 MB the gate assumes. Free memory is now free + file-backed + purgeable.
  - THE HITS' ROWS WERE COLD on every copied store: only the vector file was read through. Forced
    to the replica, release, back to back: idle probe 12.0 -> 9.9 ms, delete p50 13.9 -> 4.8,
    reindex p50 10.0 -> 6.9. Every file of the store is now read through.
  - THE IDLE ROW IS SLOWER THAN THE ROWS UNDER WRITES (M4 Pro 20.3 ms idle, 13-16 under writes),
    and that is the chip, not the harness: the same idle probe ran 2.2 ms back to back (two runs)
    and 9.9 ms one search every 50 ms. A busy machine stays clocked up. The row is now named
    "No writes, a search every 50 ms" so it reads as the cadence baseline. A single search on an
    idle Mac costing ~4x a warm one is an app question worth its own look (not taken up here).
  - Still unexplained, needs the M4's own report: its query tails (filtered p95 51.5 ms, text
    search p99 59.7, find similar p50 19.9 against 6.9 on the M4 Pro).
- After the 0.15.12 runs on 16 GB Macs (same suite id, bench-v7: no timing method changed):
  - M2 16 GB: store_build "skipped:memory: needs 3552 MB, only 5689 MB free", search_under_writes
    likewise; M4 16 GB: "aborted:swap" after 5 of 16 cases. Everything that needs the store empty.
  - THE BENCHMARK LEAKED WHAT IT READ. v7's read-through used FileHandle.read(upToCount:), whose
    Data is autoreleased and never drained on a case's thread: footprint 2.7 GB at the start of a
    run, 31.6 GB at the end (search under writes alone +19.8 GB). One reused buffer: 2.7 -> 5.4.
  - THE SWAP RULE COUNTED THE WRONG THING: swap USED growing 512 MB stopped the run, and that is
    the kernel parking the owner's idle apps whenever anything allocates on 16 GB. It now counts
    pages READ BACK from swap (vm swapins), 512 MB to stop, and the report lists every case that
    read back over 64 MB as Paged.
  - THE GATE NOW USES MEASURED PEAKS and free memory less 1 GB, not 60% of it. Every case reports
    env.footprint_peak_delta_mb (phys_footprint every 50 ms). One-bit store, release, M3 Ultra
    forced: store_build 4,248 MB, search_under_writes 1,479, delete_cost 3,129 at 500k rows, scan
    ladder 5,472 up to 2M; the old arithmetic said 3,552 / 3,552 / 1,536 / 7,104. The scan case is
    gated on its smallest rung, each rung again on its own.
  - Serving is held off for the run (ServingController.pausedForBenchmark, never persisted) instead
    of refusing to start. Isolated instance on 51399: answered, closed for the 48 s the run took,
    answered after the cancel.
- bench-v8 (0.15.13), for the ODI 2026 reviews (same-store shaping, memory against the cap, recall
  at scale, attention spread). First full-scale numbers, M3 Ultra, exact store:
  - SHAPING'S LOAD WAS NEVER ENCODER WORK. It re-indexed the same 60 files, and the store skips a
    file whose bytes it holds (and reuses chunks it has): 1,150 files/s in both arms even with
    reuse off, throughput cost 0.7%. The load now edits each copy before re-indexing it, with the
    chunk cache and cross-file reuse off, and writes into a copy of the store being searched.
    Then: 40.3 files/s unshaped, 38.3 shaped (5.0% lost), search p99 121.9 -> 111.2 ms (8.8%
    saved), p50 35.6 / 34.0 against 6.4 idle. The old 58% p99 gain on this Mac was measured
    against a load that reached the encoder only on its first pass over the 60 files.
  - MEMORY TRACE: whole-process phys_footprint every 50 ms while every kind is indexed into a copy
    of the store as it is searched, then a delete and a compaction. Peak 10,714 MB against a
    pinned 5,722 MB budget (187%), 6,710 MB before the workload started. The exact store holds
    its rows twice (host flat16 and the GPU base), so a total cap could not hold on this Mac; the
    paper now describes the setting as headroom, which is what the app ships (issue #27).
  - RECALL AT SCALE, shipped point (one bit, C = 7,680), seeded vectors: 95.31% at 1M, 94.06 at
    2M, 89.84 at 4M, 88.28 at 8M; p50 7.3 to 10.2 ms. It falls as the shortlist becomes a smaller
    share of the index. 8M took 750 s to build and score here; smaller Macs skip the rungs whose
    measured peak does not fit.
  - THE RECLAIM ROW TIMED A NO-OP: reclaimVectorHoles declines until coverage has caught up, and
    right after the kind removal it has not (0.00 s on a 48 GB M4 Pro). Coverage is now brought
    up to date first, untimed, and a reclaim that still declines leaves no row (reclaim_ran).
- bench-v9 (0.15.14), one release after four v8 reports (M3 Ultra, M4 Pro, M4, M2), with the
  harness bugs fixed in the harness and the app bugs fixed in the app:
  - THE DISPLAY WENT TO SLEEP MID-RUN. The M4 Pro's canary ran 46-48% slower after ten minutes:
    `pmset -g log` showed "Display is turned off" at that minute, and the app ran ~5x slower
    from there. The run now holds a ProcessInfo activity (userInitiated, idleDisplaySleepDisabled,
    latencyCritical), and every case is bracketed by a clock probe (bf16 SDPA at n=1272, 250 ms
    warm, median of 15): more than 20% slower than the fastest probe of the run so far (the first can land on
    cold clocks: 0.669 ms against 0.475-0.594 after), re-probed after 5 s idle, and the
    case is `throttled`, kept out of the table and the upload. Clean drift here: 0-4%.
    POSITIVE CONTROL: `taskpolicy -b -p <pid>` 40 s into a `--scale 0.05` run (background
    priority, what the app got with the display off): the six cases before it probed 0.48-0.51 ms
    and stayed ok, every case after it read 55-102% slower and was marked throttled. A second GPU
    job does NOT trip it (the probes got faster: a busy GPU stays clocked up).
  - STATUSES SAY WHY: `skipped:dependency` (the store a case needs was not built),
    `skipped:memory` when every rung of a ladder was skipped, `failed` for an ok case with no
    metrics (it used to print an empty row). A run that starts short of memory asks first.
  - THE CAP IS PINNED THE WAY THE APP PINS IT: headroom over what is resident, followed every 1 s
    over the stores the benchmark has open (PaperMemoryFollower), not one total. The follower
    leaked every store it touched at first (NSHashTable.allObjects is autoreleased, and a detached
    thread never drains): 7 live stores and 12 GB after three cases. An autoreleasepool per tick:
    0 live stores, 2,173 MB MLX after each case. The memory row is now peak over budget, budget =
    idle after a search + the 1 GB working floor + headroom.
  - WHAT THE TRACE FOUND IN THE APP (fixed in the app, not the harness):
    - AN EXACT STORE KEPT ITS ROWS ON THE HEAP (flat16, no vector file, no coverage), so the
      host copy grew with every write until the first fold and bulk writes had nothing to slice
      against. Every store is now file-backed from its first vector; an append past the
      reservation regrows it instead of falling to the heap, and the tail goes to the file every
      64 MB. Back to back, two runs an arm, M3 Ultra: store_build peak delta 3.9-4.5 GB -> 1.7-1.8;
      delete under search 11.0-11.8 s -> 4.4-4.7; remove folder 2.7 -> 1.3-1.4; remove kind
      3.2-3.8 -> 1.3; reindex 4.5-4.9 -> 2.5-2.9; reclaim now runs (2.7-3.5 s); compaction wall
      16.5-17.3 -> 4.9-6.6 s; peak over budget +2.1 GB -> +0.26-0.34 GB.
    - THE SETTING DID NOT COUNT THE WORKING FLOOR. requiredMemoryBytes now includes the 1 GB one
      indexing batch works in, and the Settings footer names it.
  - TRIED AND NOT SHIPPED: forcing one bit on the M3 Ultra (delete 8.5-9.0 s against exact
    11.0-12.6: the representation was not the cause); journal_size_limit -1 (delete 7.2 s
    against 8.7-9.1, but the RESTART waits summed the same, 9.7-12.0 s over 61 checkpoints, and
    the WAL then keeps its high-water size on disk). The RESTART checkpoint behind the write gate
    holds writers 0.5-2 s here, where the disk is 87% full and a 64 MB scattered fsync takes
    ~200 ms; it is an environment cost, not a design one.
  - MACHINE-INDEPENDENT CASES LEFT THE PER-MAC RUN: tail_rows, recall_scale, compaction and
    delete_cost gave the same numbers on every Mac (recall is a property of the vectors; the
    slopes of the row counts). They run with `--only` and the paper quotes them once. Rows that
    read the same everywhere went too: accelerator busy, cap in force, tagging overhead,
    per-file reuse.
- bench-v10 (0.17.1), after a v9 report from an M2 that could not run the suite, and Han's rule that
  the benchmark measures beside whatever the Mac is doing (CLAUDE.md, "never waits for a quiet
  machine"):
  - NO WAITS, NO GATES. The idle gaps, the throttled exclusion, the swap abort and the free-memory
    gate are gone. A case leaves a Mac only when its measured peak does not fit half its physical
    RAM (`PaperCaseCatalog.fits`, BenchCapacityTests); the rest of the machine is RECORDED: per case
    and per arm, other processes' CPU and GPU share, the slowest clock probe against the run's
    fastest, swap read back, pressure, thermal state and power. GPU time per process is
    IOAccelerator's per-client `AppUsage` (the accelerator's AGXDeviceUserClient children:
    `IOServiceMatching` on the class finds none). The report and the site carry a Conditions group.
  - ONE CONTROLLED CASE: `gpu_app`, a GPU app (a Metal kernel paced at 60 Hz) as an independent
    variable - its frame time alone, while Omni indexes and while it searches, and Omni's search and
    indexing with it running.
  - NEW ROWS: identifier query, a query leaning toward one modality, every file searchable and the
    whole pass (coverage), and the sharing-the-GPU group.
  - WHAT THE FIRST RUNS GOT WRONG, fixed in the harness: the GPU app's indexing cost read -37%
    because the searching phase before it left the engine in its typing window (the phase after
    one read 27% slower); the benchmark now ends the window (`OmniEngine.endInteractive`) after
    every simulated typing phase and at each case. Tagging overhead read 49.7% from a bimodal
    median of two independent arms; it is now the median of per-image paired differences (-0.36%).
    The scan ladder's speedups were not monotonic with arms run in a fixed order; they now run in
    ABBA blocks (0.52 / 0.55 / 0.54 / 0.69 / 0.98 x from 125k to 2M rows, headless).
  - WHAT IT FOUND IN THE APP: the store's three sidecars were `lazy` and the decode workers' first
    concurrent use built two IDIndex objects and freed one under the thread using it
    (EXC_BAD_ACCESS in IDIndex.deinit on a fresh store); they are built in init now.
  - M3 Ultra: smoke 16/16; two headless full runs 16/16, ~12.5 min each; in the app (isolated,
    uploads off) 16/16 in 13 min 54 s, other processes' CPU median 21.3% over the run.
- bench-v11 (2026-12-02), after the performance pass made the store's write 1.77x faster (index.md,
  "The performance pass of 2026-12-02"):
  - THE STORE IS PACKED BEFORE THE CASES ON IT RUN (`compact(minFreeRatio: 0)` in `store_build`'s
    settle). Under v10 it was whatever the store's own repack left: coverage's completion owes one,
    spent five seconds later, which fell inside a slow write (the rows after it stayed unpacked:
    2,026 MB) and after the close of a fast one (none packed: 2,762 MB). The same engine read bulk
    deletes 4.34 s on the first and 5.79 s on the second, and a row count at open 164 ms and 378.
    Packed, both builds' stores are 1,948-1,951 MB over six runs, and the bulk changes read 3.78,
    1.14 and 0.95 s (delete, folder, kind) where v10's partly packed store read 4.34, 1.34 and 1.11.
  - A v10 row on the store (search under load, the queries, open) is not a v11 row. The suite id
    says which.
- bench-v12 (2026-12-27, 0.25.2). Han: "previously the benchmark is always incomplete/paused/invalided on small machine when
  the machine is busy or can't run bc oom or sth. Make sure our benchmark can be run everywhere."
  - IT ENDS WITH EVERY CASE MEASURED. No case has a timeout or a budget any more. A loop has a time box
    (`PaperTimeBox.more`): past it the case takes its least number of samples and says how many ("time_box.queries=60 of 200"). What fails is
    measured once more. What was measured while the Mac slept is measured again.
  - AND AN INTERRUPTED RUN GOES ON. Each case is on the disk when it is done (`PaperCheckpoint`, `<index folder>/Benchmark/run.json`),
    for the same build and model. A quit, a crash, a cancel: Continue, or `omni benchmark`, goes on with the next case, and
    writes the million-row store again, untimed, if a case needs it. A case that took Omni with it twice is
    passed over and named. Killed in the app at 6 of 16 cases and in `omni-verify bench --state <dir>` three times: complete both
    times, but for the case that was made to kill it.
  - WHAT DOES NOT FIT AN 8 GB MAC IS NOT IN THE SUITE, rather than skipped there: the 2M-row scan needs 32 GB, everything else is the same
    everywhere, one-bit store included (`OMNI_QUANT_BASE=1` for a small Mac's store here).
  - A TIMED QUERY IS ENCODED (`BenchCases.encoded`). The engine has kept the vectors of the queries it has seen since
    2026-10-22 (v0.19.0 on), and the suite's twelve texts came round again: "Text query, encode" read 0.001 ms, and a query beside indexing
    or beside the GPU app was a scan alone, without the forward pass that does the waiting. v11 rows of those, and v10's from
    a build of after that day, are not to be compared with v12's.
  - DESIGNED FROM THE CLAIMS DOWN (docs/BENCHMARK.md; Han: "Think twice on which experiments r absolutely necessary"). 16
    cases became 12 on every Mac, 9 more run by name on one (`machineIndependent`). What changed, and what it was before:
    - WHAT A SEARCH RUNS BESIDE is every kind of file, new ones each cycle (`IndexLoad`). It was notes saved one at a
      time. The first version indexed the same files again, and from its ninth cycle on was text alone: a known file
      whose pixels did not change gets its stored vector back whatever is switched off (`samePayload`). Read off `dedup=` in the perf
      log, which is where to look when a load is changed.
    - `whole`, `layers`, `shaped`: with Nano on the M3 Ultra layers alone gain nothing (p99 123 ms whole, 143, then 44 with
      shaping): a pass is as long as one 20 ms group there. It is for GPUs a pass is long on.
    - THE SCORE BOUND AND THE FOLD ON THE FUNNEL, pinned on every Mac: 28% and 34% here. Under the ship policy an M3 Ultra scans
      240,000 rows exactly, and both read 0.
    - THE FOLD'S TWO ARMS TAKE TURNS, three rounds, each on rows newly appended. One after the other, as the last pair in the
      suite still ran, a run in which another app had 53% of the GPU during one arm read a gain of 1% for 25 to 34. That run also printed a
      clock "122% below fastest": a time over a time, and the median of 15 calls beside that app. Now the fastest of 30, as a share of the clock.
    - A SECOND OF UNTIMED SEARCHES AHEAD OF EVERY TIMED BLOCK of the bound, the fold and the scan sizes (`clockSettleSeconds`). The first run on
      an M4 Pro read 0.7% for the fold: its blocks began at 14 ms and settled at 6 after 20 queries, the GPU coming up from its resting
      clock, and the settled ones save 37%. The M3 Ultra shows it as 9 against 5.6 and hid it. Read `.runs` for a slope (first quarter against last)
      before a median is believed.
    - THE MEMORY SETTING MOVED THROUGH ITS RANGE (0 to 3 GB), one unmeasured pass first (the towers and the tags'
      vocabulary were counted against whichever value came first). What is allowed is the sum of the limits the
      setting gives (`OmniMemoryBudget.allowedAboveRest`): the arrays', the decoded media's, the page cache's. By the arrays' alone, 0 GB
      read 290 MB over. AT REST IS PAST THE FIVE IDLE SECONDS after which the app drops its buffer cache, and it is
      the case right after the index is written: 717 MB at rest headless after six other cases, 515 to 540 with none before it. Nothing grows (`footprint -p` by category): each case leaves the small allocations in pieces, 50 to
      150 MB, and `malloc_zone_pressure_relief` gives back only some. Peak above rest here: 1.30, 1.27, 1.68, 2.19 GB; indexing 44 to 46 files/s at all four.
    - A BULK DELETE WITHOUT ITS SLICES: a search waits 1.5 s at the longest, 0.11 with them; 2.8 s against 4.6 in all.
    - THE GPU AGAINST THE NEURAL ENGINE on every Mac (`accelerators`), on a second engine, compiling only what it uses
      (40 s of the 380). POWER IS THE WHOLE MAC'S (`PowerProbe`: the power controller's PSTR, once a second, no
      privilege), less at rest right before and after. IOReport's Energy Model was tried first: macOS 27.2 on this Mac
      fills in the GPU's channel only, and the Neural Engine read 0 W.
    - Coverage as a curve, by turns and file by file, on a real library's shape (1.8% of files pass 64 KB and hold 47%
      of the chunks past it).
    - THE TAGS' COST PER PICTURE (`index_image`) was two wrong readings. Headless there was no tagger, and off was compared with
      off; the case fails now without one (`attachTagger`, as the eval does it). And its second round indexed the same bytes, answered by their content key in 1 ms, so the
      median lay between 25 and 1; that was taken for large and small pictures. Every round paints new ones: 25.1 to 25.9 ms, 3.1% by pairs.
    - Off the list: p99 at rest, the first query of a filter, a leaning query, attention and recall per Mac.
  - EVERY SAMPLE IS IN THE TEXT REPORT. A value was cut at 240 characters, and every list of samples with it.
  - ON THE GPU WHATEVER THE APP IS SET TO: a Mac in Neural Engine mode ran every row on it under the same names.
  - ON THE APP'S OWN ENGINE, NEVER A SECOND ONE (`benchmarkEngine`, `benchmarkHoldsEngine`). One that lacked a tower, was on the Neural
    Engine or did not have its image labels yet got a second beside it, and the last is every run begun seconds after a launch, as
    `omni upgrade` and then `omni benchmark` is: 830 MB at rest for 600. It is loaded again whole, in its place, by the settings' own
    reload, and given back after. At rest 614 MB begun at once, 601 settled, 597 from Neural Engine mode (1.9 GB before the run,
    back on it 2 s after), 609 with pictures and sound off.
  - THE REPORT COMES BY ITSELF. With Share results on, or `omni benchmark --share`, the whole report goes to the worker, waits in
    `Benchmark/outbox` while there is no network, and is fetched here with all the others by `Tools/bench/fetch-reports.sh <dir>`,
    each checked against its own checksum. `cd worker && wrangler dev --port 8797 --var RATE_SALT:x` and `-omni.benchmark.uploadURL http://localhost:8797/omni/profiling`
    is the same without the network; `LOCAL=1` fetches from there. An isolated run without that argument sends nowhere.
  - FROM A TERMINAL: `omni benchmark`, `omni upgrade` (docs/CLI.md, "The app itself").
  - WHAT IT FOUND IN THE APP: the identifiers' queue behind the connection's lock (index.md, "The
    identifiers' runs"), and an update that left its disk image behind and removed the old app before the new one was there.
- `--only store_build,search_under_writes` runs a subset (2 min); the report marks it SUBSET RUN.
  With OMNI_SEARCH_TIMING=1 every slice, checkpoint and slow search logs its phases.
- WHAT IT FOUND ON ITS FIRST FULL RUN: a 1.3-1.8 s stall in the bulk delete (tombstones over budget
  compacted inside the delete), the WAL valve on the store queue, and an ungated folder tail
  (index.md, "Heavy CRUD"). The store is exact below a million contents on the M3 Ultra, so
  "While reclaiming space" reports not applicable there: no coverage, nothing to relocate.

## The agent eval (2026-10-20, Tools/agenteval)

What an agent gets from Omni's MCP tools and what it pays, on the labeled eval testbed, through an
ISOLATED instance (`Tools/agenteval/serve-eval.sh <bed> <new scratch dir> [app]`: an APFS clone of
the testbed's nano index, port 51399, its own socket, no Linked Macs on the network, a footprint
watchdog). Three modes of `Tools/agenteval/agenteval.py`, stdlib only:

- `probe`: every eval query through the real `search` tool, scored by file AND place, with the
  characters each call returns and its latency. Deterministic, so it is the A/B for anything that
  changes what the tool answers. Positive control: it agrees with `omni-verify eval` (MRR 0.901 vs
  0.900) once paths are compared NFC - the filesystem hands back decomposed names, and the first
  run scored every Cyrillic, accented and Hangul answer as a miss.
- `load`: N keep-alive clients plus a 1 Hz `initialize` probe. See index.md, "Served search under
  load", for what it found and for why the client must not be urllib.
- `agent`: real episodes with the `claude` CLI headless, Omni's tools only, from an empty working
  directory. Success = the answer names an acceptable file; records calls, turns, tokens, tool-result
  characters, cost, time. Here only the CLI's default model is available (Vertex). Agents vary run to
  run - one query took 16 calls on one build and failed in 7 on the other - so compare all 125
  queries, PAIRED, and treat flips that cancel as noise. ~$7 a build. It sends the synthetic
  testbed's text to the model; never point it at a real index.
- `agent --qa Tools/agenteval/qa.json`: 24 questions answered from the files' CONTENT, graded by an
  answer key. Finding a file cannot show what passages or `read_file` are for; this does (66.7% ->
  95.8% right, index.md "The agent surface"). Record the tool arguments (`trail`) - the 18 wasted
  `read_file` calls on recordings were only visible there.

## UI stress without automation mode (2026-10-20, Tools/agenteval/ui-stress.sh)

- Automation mode is off on this Mac and enabling it is a password prompt at the keyboard
  (`automationmodetool`: "requires user authentication"), so the XCUITest chaos suites cannot run
  unattended. `ui-stress.sh` drives the same model and view code in-process instead: an isolated
  instance runs OMNI_PERF_SCRIPT rounds (typing, grid/list, selection and arrow keys, Find Similar,
  sidebar, browsing, Recents, sort, a served-query search, the Shortcuts search action) with
  hangwatch at 250 ms and the footprint watchdog.
- 30 rounds, ~750 steps, 10 minutes, the eval testbed. First runs, one each: before this work no
  stall over 250 ms; after, one of 886 ms at 26% CPU, then one of 257 ms. ONE RUN EACH IS NOT A
  COMPARISON: interleaved (new, base, new, base) with the stack sampler in both builds, the new build
  had 1 and 0 stalls over 250 ms, the build before this work 4 and 2. Every one of them was one of
  two things, both in the old build too:
  - A WAIT IN `write`: 359 ms, 21% CPU, 13 of 19 samples in `omniPerfLog` -> `writeData` -> `write`
    - the harness's own log line, written on the main thread to a file on the external disk. The
    886 ms one (26% CPU, at a step boundary) has that shape. The log writes on its own queue now.
  - THE FIRST RESULT SET AFTER A CLEAR: 250-275 ms at ~100% CPU in the window's layout pass,
    `NSToolbarView layout` in 61 of 82 blocks. At a 150 ms threshold both builds show it once per
    search step: new 85 blocks, mean 184 ms, 15.7 s in all; old 86, mean 180, 15.5 s.
  Footprint, interleaved: 3,346 -> 3,336 and 3,330 -> 3,336 MB new, 3,310 -> 3,322 and 3,312 ->
  3,317 MB old, flat in all four (the swing is MLX's cache trim), so no leak; the new build sits
  15-20 MB higher (the passages' two bounded caches).
- THE FIRST-RESULTS BLOCK, AND HOW IT WAS TAKEN APART (2026-10-21). The toolbar's result controls
  (bookmark, filter, sort/view) are `if` branches on `hasResults`, so every first result set
  inserts them. `.hidden()` (macOS 15+) on always-present items with stable ids was tried first: 2.7
  blocks a round at ~170 ms against 2.8 at 184, and on Tahoe it broke the Liquid Glass grouping after
  Recents (filter, sort and view squeezed into one pill, a separator under the toolbar). Reverted.
  - WHAT THE BLOCK IS (xctrace Time Profiler, main thread, contiguous runs of 100 ms or more): the
    toolbar's layout 42% of it, SwiftUI updating its items 38% (`updatePlatformItems` - each item's
    menus built as `NSMenuItem`s - 18%, `addSubview` 21%, viewer configuration 14%), the results
    view's own layout and graph updates ~25% each. Dropping one item at a time (a measurement build):
    all three, 17 of 27 search-step blocks at 90 ms or more, median 146; without the filter menu 8,
    median 106, the rest ~69; without sort/view 3, the rest ~75; without the bookmark 17, median 129.
    The filter menu and the sort/view group are ~60-75 ms each to insert, the bookmark little.
  - SO THEY ARRIVE IN TURN (since 2026-11-03 `resultControlsShown` / `sortViewShown`, and kept once
    shown: ui.md, "A full test of the release candidate"): `toolbarHasResults` follows `hasResults`
    a frame (16 ms) later, and `toolbarShowsSortView` a frame after that, while leaving stays in the
    results' own frame (spread over frames, a clear only paid for more toolbar passes: 20 clears a
    run over 100 ms against 3-8).
    `ContentView` keeps reading `hasResults` - its empty states must not lag. Interleaved UI stress,
    10 rounds, threshold 100 ms, the build before vs this one: blocks over 100 ms 45/70 vs 22/45, over
    150 ms 25/21 vs 0/0, max 210/226 vs 139/121 ms, total blocked 6.8/9.2 vs 2.4/4.9 s; in the typing
    and search steps 10-11 blocks a step at 152-178 ms mean vs 1-3 at 102-124. The settled toolbar
    is pixel-identical in results, cleared, folder, Recents and search-after-Recents (the caret aside).
  - LEFT AS IT WAS: switching grid and list (~110 ms, both builds alike) and an occasional Find
    Similar, arrow key or browse just over 100 ms.

## The Neural Engine switch through XCUITest (2026-10-23, Scripts/compute-unit-ui.sh)

- UITests/ComputeUnitUITests: six short tests, each launching a renamed copy (OMNI_CHAOS_APP) on its
  own scratch index - GPU to ANE to GPU to ANE from Settings, six flips a second apart, the switch
  during the first pass, one index opened on each unit in turn, the first-run card, the switch off
  during a cold build - and each asserts a search answers after every change. The switch, its
  progress block and the first-run cards carry identifiers (`ane.switch`, `ane.preparing`,
  `compute.card.<unit>`, `compute.continue`); a Form row can take a click on its label, so the test
  clicks the switch's trailing edge when the centre does not move it.
- The driver runs one test per `xcodebuild test-without-building`, with the copy's own GPU time every
  second (gpuq.py), a 20 GB footprint watchdog and its crash reports; each STEP the test prints carries
  a timestamp, and Tools/ane/modestress/uisteps.py lines the GPU samples up against them.
- THE AUTOMATION PASSWORD, ONCE: `nohup Scripts/automation-window.sh 1440 sleep 86400 & disown` puts
  the prompt up for 60 s; unanswered it is gone and the holder exits. A loop that starts the window
  again until the state file appears (every ~80 s) is what got it answered by someone not watching
  the screen at that minute.
- A RENAMED COPY HAS NONE OF THE REAL APP'S GRANTS. Its model and corpus must be on the internal
  disk: Small on /Volumes/han2tb put up "OmniChaos would like to access files on a removable volume",
  the app sat behind it at "model 0%" (footprint 48 MB) and three tests failed on the 240 s timeout.
  Never answer it; copy the model.

## Two traps in driving a copy as a new user (2026-11-01)

From checking an agent's first-run review (ui.md, "A first-run review, checked claim by claim"):
- `CFFIXED_USER_HOME` DOES NOT KEEP PREFERENCES OUT OF THE REAL HOME. The renamed copy's defaults
  (`NSWindow Frame main`, the split view's frames) were written to ~/Library/Preferences/<its bundle
  id>.plist, and the next copy launched under the same id restored the first one's 1,000 x 660 window
  even after `defaults delete`. A first launch is a bundle id that has never run (here
  io.hanxiao.omni.review2 opened at 1,280 x 800); delete the test domains afterwards.
- A DRIVER THAT WAITS ON THE MAIN QUEUE DELAYS EVERY MAINACTOR JOB. The review's in-app driver ran
  its `wait` as `RunLoop.run(until:)` inside a main-queue timer handler: the run loop spins, AppKit
  draws, but the main queue cannot drain, so a search's `MainActor.run` sat until the wait ended -
  results 2-4 s after a 12 ms store search, read as a slow first query. Hangwatch stays silent (the
  main thread is not blocked). Wait outside the app, and poll a quick read instead.

## The test instance that stood the installed app down, and comparing answers across builds (2026-11-12)

Found while proving the 0.20.3 update (docs/screenshots.md, "Video only").
- AN ISOLATED RUN UNDER THE REAL BUNDLE ID STOOD THE INSTALLED APP DOWN. The single-instance guard
  stood a launch down for ANY running process with its bundle id. An isolated build of the tree
  (`-omni.dbDir`, its own index) was running when the installed app relaunched after an update: it
  activated the test instance and quit, and the user's Omni stayed closed. The guard now stands down
  only for a copy on the same index (`AppDelegate.otherCopies().sharing`: a running copy without
  `-omni.dbDir` among its arguments, `AppModel.isIsolatedRun(pid:)`). Controls, on a renamed copy,
  with a stand-in process of the same bundle id (perf-script step `copies` logs both lists): none
  running `running=[] sharing=[]`; the stand-in `running=[pid] sharing=[pid]`; the stand-in started
  with `-omni.dbDir /x` `running=[pid] sharing=[]`.
- EVERY ISOLATED RUN IS A RENAMED COPY all the same (`Scripts/chaos-app.sh <built app> <new dest>`,
  `io.hanxiao.omni.chaos`), not only the UI suites: an installed app older than this fix still stands
  down for the real id, and Launch Services, TCC and the screenshot filter all go by bundle id. The
  copy's executable is still `Omni`, so `pgrep -x Omni` lists it; tell instances apart by pid.
- A RUN DIRECTORY OPENED AGAIN REPLAYS ITS STEPS. `OMNI_PERF_SCRIPT=listen:<dir>` runs every step
  file in the directory from 0, so a cloned or reopened run fed its shots a second time. Move the
  steps folder aside before the second launch.
- AN INDEX CLONE IS OPENED AT THE PATH IT WAS BUILT AT. Rows hold absolute paths; a clone opened
  elsewhere has every file missing and a pass that removes them.
- THE SAME SEARCH CAN ANSWER DIFFERENTLY IN TWO LAUNCHES OF ONE BUILD. The served passage step
  spends 30 ms per answer at a rate it measures itself (`charsPerMs`, a moving average per
  process), so how many results get a recovered passage depends on what that process had timed
  before. Compare round n of one launch to round n of the other, and when one answer of twelve
  differs, look for the passage lines before the index.
- FED SHOTS LEAVE A TEXT BACKLOG. 150 fed frames index in seconds and their screen text is read for
  about a minute after; answers taken inside that minute differ run to run by which shots have
  words yet. Wait for `enrichment:` and a quiet log.
- A KILL TRIAL ENDS IN THE SAME ANSWERS, NOT ONLY THE SAME FILES. The state digest (`shotbench
  state`) was equal after every kill while a served answer was not: the kill had only changed how
  the index was opened, and the two ways of opening disagreed (index.md, "A file's facts"). Diff the
  answers of a killed run against the unkilled one, every time.
- WHAT DIFFERS BETWEEN TWO RIGHT RUNS. `status.json`'s `indexed_at`; one text file's snippet window
  (the passage budget above); and results with the SAME score, which come in row write order:
  three shots of one repeated fed frame, score 0.25153881311416626 each, changed places after a
  kill inside the text backlog had their rows written in another order. Compare such answers as
  sets with their fields.
- THE STATE DIGEST CARRIES EACH SHOT'S PATH, so two runs compare only at one path: every trial is
  cloned to the same directory and the one before it moved aside.
- A FRESH INDEX ASKS WHERE OMNI RUNS, and the choice covers the content pane: the timeline is never
  built, `shotopen` logs `shot-show found=true` and every timeline step after it logs nothing.
  Start a scripted run on a new index with `-omni.computeUnit gpu -omni.computeChoicePending NO`.
- A `quit` STEP PRINTS TIMEOUT. The app is gone before it can acknowledge the step; check the pid.
- TEST FRAMES THAT DIFFER ONLY IN A LINE OF TYPING ARE THE SAME FRAME TO A TEST. Two of them differ
  by a mean of about 0.2 a pixel, under the 4 a decoded frame may differ from its source by; a test
  that must tell which frame came back uses a different page per look (mean difference over 12).
- A DEBUG BUILD DOES NOT GENERATE DAYS OF HISTORY. The thirty-day history of the scale trial took
  1,992 s in release, by 0.20.2's own code (a worktree of the tag); the debug test binary is many
  times slower at the encoder's software side.
- ONE FED FOLDER IS ONE SESSION (its frames are 5 s apart): `shotdelete:session` removes all of it.
  Feed a second folder hours back (`shotfeed:<dir>|60`) for a second session or day.
- A WRITE COMPARISON FEEDS FRAMES NEITHER INDEX HAS SEEN. 0.20.2 keys a shot's content by its
  picture, 0.20.3 by its time and display: the same folder fed a second time is `dedup=10` in the
  old arm and new work in the new one. The frames are made new by a crop of a few pixels and a
  rescale.
- `wait:<n>` AS A LISTENED STEP STALLS THE SCRIPT (no later step ran; the instance was stopped by
  pid). Pause in the shell, between two calls that each wait for their `.done`.
- THE MENU BAR FOLLOWS THE SELECTION A TURN LATER. `menustate:File` in the same step file as
  `select:<n>` read the menu of no selection (Open off). Select, pause, then read.
- A BACKGROUND BUILD'S STATUS IS ITS LAST COMMAND'S. `build ...; echo "exit=$?" >> log` reported
  0 over a failed build (exit 65), and the renamed copy made next was the build before. End the
  command with `exit $rc` and read the log's `error:` lines before copying the app.
- A MENU IS PICTURED OPEN BY `menushow:<menu>` (popped up over the window, closed after 4 s) and
  `screencapture -l` of the menu's own window, which is on another layer than the app's windows.
- `menu:<title>` GOES TO THE FIRST RESPONDER. After a `search:` step that is the search field:
  `menu:Select All` selected the field's text (the menu still read one path) and `menu:Move to
  Trash` was the editor's delete-to-line-start. Send `resign` first.
- `select:<n>` COUNTS THE LIST AS DISPLAYED, which is not the order of `dumpui`'s `results`: a
  trash test picked row 40 by the dump and moved another file than the one intended. Read the
  selection back (`dumpui`) before the step that acts on it, and act only on generated files.
- A HOSTING VIEW IS FLIPPED. `menushow` popped the menu at `bounds.maxY - 60`, the window's bottom,
  and the picture was cut off; the step asks `isFlipped`.
- AN ALERT IS ITS OWN WINDOW (layer 8), not a sheet of the main one: `winall <pid>` lists it, and
  `screencapture -l` takes it by its id. With one open, a scripted run is stopped by pid.
- A PLAIN BUILD PRINTS NO `counts[...]`. The body counters are inserted for a count
  (`Tools/uiprobe/probes.py add`, build, renamed copy, `remove`), in BOTH trees when two builds are
  compared (the old one in a worktree of its tag); the product left in `.build/xcode-rel` is then
  the counted build, so the release build is made again before anything is copied from it.
- COUNTS COMPARE WITHIN ONE REGIME. A window whose rows are not drawn (idle screen, window behind
  others) counts only the menu bar and the toolbar; one that draws them adds ResultRow and
  Thumbnail by the dozen. `wait:6` at launch read FolderRow 4 or 5 between runs of one build.
- `pgrep -x Omni` CAN LIST A PID THAT `ps` DOES NOT HAVE, for a moment after an instance quits
  (5366, twice). Name the instances by `ps -p <pid> -o lstart,command` before concluding one is left.
- A COPY IN A TEST RUN WENT TO THE USER'S CLIPBOARD. `OmniPasteboard` wrote the general
  pasteboard whatever the run, so the `shotcopy` steps of the 0.20.3 proof replaced what the user
  had copied (with test files; nothing of theirs was read). With `-omni.clipboard.pasteboard <name>`
  every copy Omni makes goes to that pasteboard, and the `pasteboard` step logs what is on it
  (it refuses the general one). `copypath` is Copy Path on the selection.
- A SCHEME IN A PATH ARGUMENT. NSString's `expandingTildeInPath` collapses `omni://screenshots/x`
  to `omni:/screenshots/x`, which then reads as the relative path "/omni:/...". Expand only what
  has no scheme (`expandedPath`).
- TWO LINKED COPIES ON ONE MAC: `$S`-style launcher with its own serving port, socket and link
  port per instance, linked by `linktool seed <asker's link dir> <answerer's link dir> 127.0.0.1
  <answerer's link port>` with both quit. The asker then sees the answerer under the name it
  advertises (`-omni.link.name`), not the "app" the seed wrote.

## Steps added for the day, the pool and a lived session (2026-11-30)

- `dayturn:<n>`: the model's day n days on, told with the system's own `NSCalendarDayChanged`
  (ui.md, "The day that did not turn"). New searches are still dated by the real clock, so after
  `dayturn:1` they land under "Yesterday".
- `pump`: an empty event, handled by the app, which drains the main thread's autorelease pool
  (ui.md, "The pool nothing drained"). `-omni.mainPoolDrain NO` is the arm without the drain.
- `shotfeed:<dir>|<hoursAgo>|<seconds apart>`: the session a moment at a time, each moment's shots
  handed to the indexer as they are stored, for what a lived session holds in memory and costs a
  shot. Without the third part the whole session is stored first and indexed as one batch.
- `listen` logs `listen <n> done counts[...]` after each file of steps: the bodies that ran for
  it (end the file with a `wait` for the draws to land). `dumpui` carries `historyFolders` (title,
  searches, open) as the sidebar words them, `calendarDay` and `mainPoolPosts`.
- A renamed copy is a new user: it stops at "Where Omni runs" until `-omni.computeUnit gpu` is among
  its arguments, and every step after that is sent to a window showing the chooser.

## The README's pictures, and the steps for them (2026-12-02)

Since 2026-12-23 the pictures are 2x with the window lit, on any display: `demo-app.sh` starts the
instance for `shots.sh`, for the site's clips (`clips.sh`) and for the films' takes, on a virtual 2x
display (ui.md, "hanxiao.io/omni"). The home has photos (`photos.tsv`), NASA's launch film and spoken
memos, in Pictures, Documents, Papers, Movies, Recordings and Projects. `MODEL=<dir>` names a model
other than the installed one, `ROOTS`/`MAPDIR` a fuller folder for the map. The map's (2026-12-23) is 369 COCO photos
under CC BY 2.0 with no people in them, credited one by one in `map-photos.tsv`, and the eval's notes. `listen` has no `type:`
step: a query is typed as one `edit:<text so far>` per key. The points below on 1x and grey lights are
how it was before.

- `Tools/readme/demo-home.sh <dir>` builds a home of public material (this repository's text, the
  eval's office files, sixteen arXiv papers, eighteen Met open-access paintings, the site's films, a
  spoken note, a typeset scan); `Tools/readme/shots.sh <home> <new scratch> [app] [name...]` indexes
  it in an isolated renamed copy and writes `docs/assets/readme/<name>-<light|dark>.webp`. Nothing
  of the user's is on a picture, and the screen is never captured: `shotwin` writes one window as
  the window server draws it.
- `frame:<w>x<h>@clear` moves the window from under the pointer. The pointer does not move in a
  run nobody sits at, and wherever it rests the row under it is drawn hovered in every picture.
- `listen` now takes the OCR workspace's steps (`ocropen`, `ocrleave`, `ocrwait`, ...). They were
  the scripted run's alone, so a listening harness that sent one read "unknown step" and the
  workspace stayed empty. `ocr` first: the session exists once the workspace has been shown.
- The timeline's day is fed, not recorded: `Tools/readme/frames.swift` draws the home's own files as
  a full-screen viewer shows them (a paper two pages at a time, a deck's slides from `omni-pages`,
  paintings), one `shotfeed` per shot with its own `hoursAgo`, since a feed's moments are 5 s apart
  and a day of them would be one dot on the track. `browse:<dbDir>/Screenshots` opens the timeline.
- `appearance:<look>` sets `NSApp.appearance`, which nothing in the app does. After it a toolbar
  group over the OCR workspace stayed drawn in the old appearance, glass and symbols both, until the
  toolbar was next laid out: four of four times when the document had been transcribed in that
  process before the first change (the Open, Save, Copy, Share group), every group once in the Raw
  Text view, never after a later change. The share item as a plain button changed nothing (tried,
  reverted). `shots.sh` switches the view away and back after each change. NOT KNOWN: whether a
  change of the system's appearance does the same. That is the path a user takes, and trying it
  changes the whole Mac, so it was left for a person at the window.
- The pictures are at the display's scale (1x on the 1920 x 1080 display they were taken on: 1,348
  x 868 for the 1,280 x 800 window with its shadow), and the traffic lights are grey: activation
  is cooperative since macOS 14, and a background launch is not given the key window. Taken again on
  a Retina display, by hand in front of the window, they are 2x and lit.

## The suite on a Mac that is not the bench Mac (2026-12-02)

An M4 Pro MacBook on macOS 26.7 with Xcode 27.2, the Nano model only, no external volume.

- `OMNI_NANO_MODEL_DIR` alone. With `OMNI_MODEL_DIR` unset the Small tests skip (20); pointed at
  Nano they fail on "nano_text" and on parity, which reads as five engine failures and is none.
- TWO TESTS FAILED ON THE COMMITTED TREE THERE, both for what the Mac is, and both now say so:
  - `PhotoSourceIndexTests.testUnreadablePhotoSourceDoesNotSweepItsRows` seeds a Photos row no
    asset stands behind and expects it kept because the source cannot be read ("never granted").
    A shell launched from an app that holds the Photos grant can read it, and the row is rightly
    swept. The test skips when `PhotoLibrary.isAuthorized`.
  - `ScreenTextTests.testALineAcrossPiecesIsReadOnce`: this macOS's reader gives four words of one
    line as two ("invoice 207", "paddle 211", "quarry 212", "saddle 214"), mid-piece, far from any
    seam; 21 lines of 21, nothing lost and nothing twice. The count and the word-for-word check
    counted them as four words too many. The test joins two neighbours that spell the word drawn
    at their place and counts each as a misreading, so a gap put in at every seam (60 words of
    380) still fails the 97%.
- THE EVAL NEEDS NO VOLUME: `omni-verify evalbed <dir>` builds the bed where it is told (index.md,
  "The performance pass of 2026-12-02": how two indexes of one bed compare). It needs `omni-pages`
  beside `omni-verify` (`swift build -c release --product omni-pages`, in the baseline's tree too)
  and refuses to run without it: five runs here scored a bed with no Numbers words and no deck
  pictures before the served probe showed it.
- THE PROBE AND THE EVAL AGREE ON THE FILE, NOT ALWAYS ON THE PAGE. On the final build the probe
  reads R@1 0.826 against the eval's 0.832: the same file for every query, and two `long` queries
  whose served passage starts at the foot of the page before the labeled one. That is the
  passage's page by design, not a regression; an A/B through the probe compares probe with probe.
- A SERVING INSTANCE FROM THIS MAC'S SCRATCH FOLDER NEEDS A SHORT PATH: the CLI's socket path is
  capped at 103 bytes. A link to the scratch folder from a short one (`/tmp/claude-501/sp`) and
  `serve-eval.sh` given the linked paths, with a renamed copy of the app as its third argument
  (`Scripts/chaos-app.sh`), so its preferences are the copy's.
- `Tools/agenteval/cold-probe.sh <bed> <new scratch> <renamed app> [keepcache]`: the copy's Metal
  cache moved aside, a fresh clone of the bed's index served, every eval query asked once in
  order, the searches over 120 ms listed, the perf log's `passages` and `served-search` lines
  beside them. One search of 600 ms among 195 does not move a p50 or a p90; it is found by asking
  each query once of a new instance and reading the worst. It refuses the app's own bundle id.

## An older macOS in a virtual machine (2026-12-02)

The claims about macOS 14 and 15 had been read off the binary (deployment target 14.0, every
Liquid Glass symbol weak, each use behind an availability check) and off code. `Tools/oldmac/
review.sh <tart machine> <renamed Omni.app> <new out dir> [documents]` runs the app there: a Tart
machine from a Cirrus Labs image (`macos-sonoma-vanilla`: 14.8.7; `macos-sequoia-vanilla`: 15.7.7;
`macos-golden-gate-vanilla:27.2` for the system after Tahoe; user admin, logged in, Remote Login
on), the app, the Nano model, the OCR model and a folder of documents copied in over ssh, and
`guest-review.sh` driving the copy through the perf script in the guest's own session (a process
started from ssh as the console's user reaches the window server). `shotwin` pictures a window as
the guest's window server draws it; no Screen Recording grant is involved, the app pictures its own.

- THE GUEST'S GPU IS NOT A GPU TO INDEX ON. The paravirtual device loads Nano (weights 0.4-1.3 s,
  the self-test 1.3-3.3 s), passes the media self-test and embeds queries; the launch pass over
  eleven documents ended in `[METAL] Command buffer execution failed: Caused GPU Hang Error` and the
  process. The folder is added paused (`-omni.pausedRoots`), so the list is empty there and
  everything around it is real. An OCR run is not expected to survive either: the find bar is
  pictured as the document opens.
- What it found that reading had not: the OCR find bar's chip-wide patch of bar material and the
  hairline between Back and Forward, both before Tahoe only (ui.md, "A second reader").
- Tart is a download (github.com/cirruslabs/tart releases, a notarized app with the `tart` binary
  inside), an image 24 GB compressed and 30 on disk; `TART_HOME` moves its store. macOS allows two
  guests at a time.
- A NEW GUEST HAS NO python3 (the stub asks for the developer tools): the 27.2 run printed "no
  ui.json" for every state line while the perf log beside it had the clicks. The guest's driver
  reads the app's JSON with `plutil -extract <key> raw`, which every macOS has.
- A SHEET IS NOT IN ITS WINDOW'S PICTURE. `shotwin:main` with the Link sheet up gave the window
  dimmed and no sheet (the sheet is a window of its own), and read as "the sheet was pictured" for
  a day. `shotwin:sheet` pictures the window that has a sheet with the sheet over it (the window
  server's own composite of this app's windows above that one; no other app's window is in it).
- The welcome screen is never `ready`, and the perf script waited for ready: `OMNI_PERF_SCRIPT_PHASE
  =any` starts it whatever the phase.
- zsh KEEPS `$!` AS WRITTEN IN AN ASSOCIATIVE ARRAY ELEMENT'S ASSIGNMENT (`PIDS[$1]=$!` stores the
  two characters). A driver of two instances that kept its pids that way killed neither and its
  footprint watchdog watched nothing: both instances were found by `pgrep -x Omni` afterwards,
  which is why that check ends every run. `local pid=$!; PIDS[$1]=$pid`.
- THE LINK SHEET IS PICTURED THROUGH A REAL PAIRING: two isolated instances of one renamed copy
  (their own index folders, so their own identities; `-omni.link.port` 51499 and 51498,
  `-omni.link.bonjour NO`), `linkwindow:open` on both, `linkpair:127.0.0.1:51498` on the first,
  `linkcode:<file>` there and `linkaccept:<file>` on the second, `shotwin:sheet` at each state.

## A copy that died, and what a take shows (2026-12-30)

- A COPY THAT QUIT UNEXPECTEDLY IS ASKED WHETHER TO REOPEN ITS WINDOWS, by AppKit, in a modal alert before
  `applicationDidFinishLaunching`: the launch after a positive control (89 deaths of the chaos copy) loaded its model,
  indexed, logged `pass-done` and never opened a window or took a step. Read from a `sample` of the main thread
  (`NSPersistentUIRestorer promptToIgnorePersistentStateWithCrashHistory`). A probe that expects a build to die launches
  with `-ApplePersistenceIgnoreState YES`.
- AN OBJECTIVE-C EXCEPTION RAISED UNDER A SWIFT TASK HAS NO TEXT. Issue #36's `NSInternalInconsistencyException` came through
  the display cycle with its reason in the log; the same exception raised while a `Task` moved the pointer died as
  EXC_BREAKPOINT in SwiftUI's hit testing with nothing written. Whether a build holds is read from the process, not from the
  absence of the reason.
- THE POINTER AT A HAND'S PACE. Eight drags in one turn of the main thread reset no cursor rectangle in between and never met
  #36; `shotpress:slow|x,y|x,y` sends them 25 ms apart and resets after each.
- A TAKE IS KEPT AS RECORDED (`-qp 0`). x264's key frame every 250 was a step 7 times the usual one in the frame differences,
  in the whole window, and read as a break in the motion until it was seen at frames 250 and 500 of every take.
- A BROKEN FRAME IS UNLIKE BOTH ITS NEIGHBOURS WHILE THEY ARE LIKE EACH OTHER (`linkmap.py check`). "Far from the frame before" also
  counts every frame after one the recorder held.
- THE CONTROL RUNS LEAVE CRASH REPORTS: `~/Library/Logs/DiagnosticReports/Omni-<date>*.ips` under the copy's bundle id
  (io.hanxiao.omni.chaos), 25 from this round's hundred or so deaths.
- THE RELEASE IS PROBED AS IT IS DOWNLOADED: the notarized DMG's app, renamed (`Scripts/chaos-app.sh`), through the three
  probes. 0.25.4: `died: 0` in each.

## The windows in eight languages, and the pages (2026-12-30)

- `Tools/i18n/shots.sh <renamed app> <new scratch> [language...]`: an isolated copy per language (`-AppleLanguages "(de)"`, the
  argument domain, so nothing is kept anywhere), 21 pictures each through `shotwin`: the welcome screen, the main window idle,
  with results as a list and as a grid, a folder's browser and its map, Recents, Clipboard, Screenshots, the OCR workspace, the
  Link a Mac sheet, About, Keyboard Shortcuts and the eight Settings panes. About a minute a language; each instance comes to
  the front for its pictures. `ONLY=settings` and `PANES="general models"` take less.
- THE WELCOME SCREEN IS NEVER READY. The perf script waits for `phase == .ready` before its first step, and the welcome
  screen (`-omni.forceOnboarding YES`) is the phase before a model: no step ran and no picture came. `OMNI_PERF_SCRIPT_PHASE=any`
  runs the steps whatever the phase.
- A WINDOW IS NOT FOUND BY ITS TITLE. `shotwin:shortcuts` looked for the window titled "Keyboard Shortcuts", which is its
  English title only. The window is `ShortcutsWindow.window`, and the step `shortcuts` opens it (the menu item's title is
  translated too, so `menu:Omni Keyboard Shortcuts` finds it in English alone).
- THE PICKER THROUGH A REAL INSTANCE: `Tools/i18n/switch.sh <renamed app> <new scratch> [language]`. Started with no
  `-AppleLanguages`, so the copy runs in what its own defaults say (io.hanxiao.omni.chaos, never Omni's): `language:<code>`
  is what the menu does, the app ends and its helper opens it again with the same arguments AND the `OMNI_` variables it was
  started under (`Updater.relaunch`: without them the second life had no script to read and nothing could look at it). A new
  life reads its steps from the first, so the harness empties the folder between lives. The choice is removed at the end.
  Run on the final build: English, `language:ja` (kept: `(ja)`, the window and Settings in Japanese), `language:en` (nothing
  kept: it follows the system again). Two faults were the harness's own. Each life begins `-omni.stderrFile` anew, so
  counting index passes in one log found one whatever the life: the log is moved aside per life. And the Mac's first
  language is "en-US", which the menu does not offer: the step is given what the menu would offer for it ("en").
- THE README'S PICTURES SHOW AN INSTALL'S PATHS. Settings > Models has two Location rows, and the demo instance drew the
  scratch folder's path in both. The model and the transcripts are reached through links under the demo home's
  `Library/Application Support/Omni` (`Tools/readme/demo-app.sh`), named WITHOUT `/private`: under `CFFIXED_USER_HOME`
  Foundation's home is `/tmp/...`, and `abbreviatingWithTildeInPath` leaves a path that begins `/private/tmp` in full.
- THE SITE IN A BROWSER WITH NO PROFILE OF ITS OWN IS SOMEBODY ELSE'S PAGE. Headless Chrome started without
  `--user-data-dir=<scratch>` joined the Chrome already running and photographed what that one had open. And its window is
  never narrower than about 500 points: a "390 px" picture is a crop of a wider page, not a phone's layout (520 was used).
- A BUILD COMMAND THAT ENDS IN `tail` EXITS 0 WHATEVER THE BUILD DID. One failed build read as passed for one step (a private
  type named from another file). The log's own `exit N` line is the result.
