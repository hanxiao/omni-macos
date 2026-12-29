# The omni command line

`omni` lets agents and scripts use the running Omni app from a shell. It never loads a model: it
talks to the app, starting it if it is not running.

## One interface, three ways in

The MCP tools in `App/Serving/MCPAdapter.swift` are the interface. Everything else reads them:

- MCP clients call them over `POST /mcp`.
- `omni` is a generic MCP client. It asks for `tools/list` and turns each tool into a subcommand
  whose flags are the tool's parameters (`top_k` is `--top-k`, a list repeats its flag, a boolean
  is `--flag` / `--no-flag`, and the first required parameter takes the bare words; a tool with
  none names the one that does in its `_meta`, shown as `[<query>]`: `search` lists a time range
  with no query). A tool or parameter added to the app shows up here with no CLI change.
- SKILL.md is rendered from the server's `initialize` instructions plus `tools/list`
  (`Sources/OmniCLI/AgentSkill.swift`, compiled into both the app and the CLI). `omni skill` and
  Settings > Serving > SKILL.md print the same bytes.
- `Scripts/agent-files.sh` writes that text into the files agents find Omni by: `skills/` (for `npx skills add`),
  `plugins/omni/` (Claude and Codex) and `server.json` (the MCP Registry). Its front matter is YAML with unquoted
  values: a colon and a space inside one, and no agent can read the skill (0.25.2; the script refuses it now).
  `hanxiao/omni-macos-plugin` is what Claude's directory takes: no MCP server (a local one is for Verified
  organizations only) and a skill of its own that only searches and reads on this Mac
  (`Scripts/plugin-repo-skill.md`, `Scripts/plugin-repo-readme.md`), as "Omni for Mac" ("Omni" is another connector there). Its own workflow makes
  it from the latest release (`Scripts/plugin-repo.yml`).
- REST `/v1/search` reads its filters with the same code as the MCP tool
  (`App/Serving/SearchArgs.swift`), flat as the tool takes them or in a `filters` object, and
  refuses a field it does not take. Its own fields are checked by the tool's schema and the tool's
  check (`SearchAdapter.ownSchema`), so a value of the wrong type or out of range is a 400 with
  the tool's message, not a default; `top_k` goes to 200 here. It pages from the same pool (at
  least 30 deep), so a page is a slice of the tool's ranking; only the output format differs.

## History

A search from the command line is recorded with source `cli` and drawn with a terminal icon in the
History drawer, beside REST (globe) and MCP clients (the MCP mark). It is an MCP call, so the
surface is decided by transport: the socket's router reports `.cli`.

## Transport

The app serves its HTTP router on a Unix socket at
`~/Library/Application Support/Omni/omni.sock` whenever a model is loaded. This is independent of
the Serving toggle, which opens a TCP port. The socket is mode 0600, so only the user can connect,
and it needs no token. A socket left by a crash is cleared on the next launch. A live one belonging
to another Omni is left alone. Isolated runs (`-omni.dbDir`) get no socket unless they pass
`-omni.socketPath`.

`omni --url http://host:port --token T` uses HTTP instead, for another Mac's Serving on the LAN.

## omni mcp

`omni mcp` is the app's MCP server on stdin and stdout, for a client that starts its servers as
commands. Claude Desktop is one: an entry of `claude_desktop_config.json` must have a `command`, and it
skips one with a `url`, which is what Settings > Serving > MCP told people to put there until 0.23.2.

It passes messages through and adds nothing (`Sources/OmniCLI/StdioMCP.swift`): a line in is sent over
the socket as it is, the app's answer comes back as one line, so the tools, their schemas and their
answers are the app's. What it does itself:

- A 2026-07-28 request repeats its method, name and revision in HTTP headers, which a client on stdin
  has no place for: they are made from the body.
- Every request gets an answer, an error in JSON-RPC's form when the app gave none. A notification
  never does.
- Requests run beside each other, up to eight, so an `ocr` does not hold up a search.
- Its calls count as MCP in History, not as the command line: they carry no `io.hanxiao.omni/cli`.
  serving.log names it `omni-mcp`.

Each release also carries it as `omni-mcp-<version>.mcpb` (`Scripts/build-mcpb.sh`): the app's own
signed and notarized `omni` with a manifest, 0.3 MB, which Claude Desktop installs from the file.
Taken out of the app it opens Omni by its bundle id, and says where to get it when there is none.

Checked with the MCP Python SDK 1.30 and 2.4: initialized 15 ms after the process starts, 50 pings at
once in 34 ms.

## The app itself: omni upgrade, omni benchmark

For a Mac that is worked on from another one (`Sources/OmniCLI/AppCommands.swift`):

    ssh studio /Applications/Omni.app/Contents/Helpers/omni upgrade
    omni benchmark --share           # 15 to 30 minutes on most Macs; the table on stdout, how it goes on stderr
    omni benchmark --status --json

- They are not tools. `tools/list`, `omni skill` and `omni mcp` do not have them: an agent has no reason to
  restart Omni or to take the Mac for half an hour. They are the methods `omni/upgrade` and `omni/benchmark` of the
  socket (`App/Serving/AppControl.swift`), answered to `omni` alone, on no TCP port, and before the rule that
  holds every other request off during a benchmark.
- `omni upgrade` is the app's own updater without its window: the same feed, download, checksum and
  signature check, and an Omni that comes back in the background. It is over when the new version answers. It says no
  while a transcript has unsaved edits or a benchmark is running.
- `omni benchmark` starts a run or follows the one that is going. Ctrl-C leaves it going. When Omni quits in the
  middle, the command starts it and the run goes on where it stopped; a test that takes Omni with it
  twice is passed over. No sheet is left on that Mac's screen. `--share` sends this one report and
  changes no setting.

## Starting the app

When there is no socket and no Omni process, `omni` launches the app it ships in, in the
background (`open -g -j`), and waits up to 3 minutes. If Omni is running but has no socket (still
loading, or a version from before the socket), it does NOT run `open`: that would send the app a
reopen event, which shows its window. It waits 60 s, then says to update Omni.

## Shipping

Built from `Sources/OmniCLI` by the `omni-cli` tool target in `project.yml`, signed with the app,
and embedded at `Omni.app/Contents/Helpers/omni`, not `Contents/MacOS`, because `omni` and `Omni`
are the same file on a case-insensitive volume. Settings > Serving > Install links it into
`/usr/local/bin`, asking for an administrator password when that folder is not writable. The
skill uses the absolute path, so agents need no install.

## Design principles, and how each is met

From "CLI is All Agents Need", reviewed 2026-10-07:

- One tool. `omni` is one command; the skill names its subcommands and shows examples, and every
  option stays behind `--help`. The skill went from 125 lines (every flag of every tool) to 44.
- stdout is data, stderr diagnostics. The server marks blocks that are about the answer rather
  than the answer - "No results for ...", the empty-index note, the image cap, the OCR page range
  - with `_meta` `io.hanxiao.omni/stderr`, only on calls the CLI marks with
  `io.hanxiao.omni/cli`. So `omni ocr scan.pdf > scan.md` is Markdown, and an empty search leaves
  stdout empty and explains itself on stderr. Other MCP clients get the same bytes as before.
- A picture is a file. A terminal shows no image and Claude Code's reader refuses HEIC, which
  Omni's own screenshots are, so `read_file` on an indexed image answers with a JPEG whatever the
  file is (`--max_edge` for more pixels; a screenshot up to the display's own size, from the
  history), and `omni` saves each picture a command returns under `$TMPDIR/omni-pictures`, named by
  its content, and prints the path where the picture was: `omni read_file
  omni://screenshots/20261112200123` (a screenshot is a link, not a file: docs/screenshots.md,
  "A shot as a link"; `--region` four times, left top right bottom, cuts a part at full
  resolution, and shows a PDF's `--page` as a picture) prints one path, `omni search ...` of pictures one `picture:` line under its rows, the sheet of them all
  (a search half of whose results or more are pictures, or any with `--include-images`; `--include-images false`
  for none; a `picture:` line a sheet when one does not hold the page), and
  `--json` adds `pictures` (each the file and its picture). Saved by `omni`, not by the app, so it
  is on the disk of whoever ran the command; pictures older than a day are removed. The server
  names the file of each image block in `_meta` `io.hanxiao.omni/picture`, on CLI calls only. REST
  has no read route and gained none: `/v1/search` returns paths and the `screenshot` object, and
  with `"include_images": true` the same sheets as `sheets` (an array, each a base64 JPEG with the
  `results` on it; only when asked, never by itself: notes/index.md, "A sheet of the pictures").
- Progressive help. `omni --help`: the commands and two examples. `omni <tool> --help`: usage, the
  first sentence, examples, one line per option. `--help-all`: every description in full.
  Examples live once, as argument sets in each tool's `_meta`, and are rendered as commands. A
  boolean that defaults on (JSON Schema `default`) shows as `--[no-]flag`.
- Errors that course-correct. Unknown commands, options and enum values suggest the closest
  match; a missing argument shows usage and an example; server errors are reworded into the
  CLI's terms (`'modified_after'` becomes `--modified-after`, `'query'` becomes `<query>`).
- Consistent output. Plain text is the same "N. path  (meta)" lines MCP clients read; `--json` is
  structuredContent, built by the same row builders as REST, so `omni search --json` and
  `/v1/search` have the same fields. Paging is one of them: `more` says whether a next page exists
  (`ranked` is how deep the ranking was cut, not how many files match), and the text names the next
  `--offset`. A `read_file` answer that stops inside a page or a line says so, with `cut` (`shown`,
  `length`, `resume_offset`) in `--json`.
- Exit codes: 0 done, 1 the command needs fixing (bad option, or the tool rejected an input),
  2 Omni unavailable or failed, 130 interrupted (default SIGINT, measured as a kill by signal 2).
  An answer that is not a tool result (the server's own HTTP 400, an envelope with no result) is 2
  with what the server said; it printed nothing and exited 0.
- `--` ends the options: `omni search -- --force flag` searches for "--force flag". `--help` after
  it is part of the query.
- Raw at the pipe: blocks are joined by single newlines; `--json` carries full snippets, the text
  output a preview set by `--max-snippet`.

Not met: plain output is meant for reading, so a script wanting paths uses `--json` (`omni search
x --json | jq -r '.results[].path'`) rather than cutting lines.

## Commands

    omni search "invoice from february" --top-k 5 --modified-after 2026-02-01 --ext pdf
    omni search "tax return 2025" --macs none  # this Mac only (linked Macs are searched by default)
    omni search --modified-after 2026-11-10T14:00:00-08:00 --modified-before 2026-11-10T15:00:00-08:00
                          # no query: the files last modified in that hour, newest first
    omni search --modified-after 2026-11-10T14:00:00-08:00 --modified-before 2026-11-10T15:00:00-08:00 --macs Studio
                          # the same hour on a linked Mac, which is asked only when named
    omni get_linked_file /Users/me/tax-2025.pdf --mac Studio   # a linked Mac's file, copied here
    omni search "quarterly revenue" --offset 10     # the next page, as the first one names it
    omni search -- --no-verify                      # a query that starts with dashes
    omni read_file ~/Papers/book.pdf --page 12      # one whole page; --max-chars keeps to a size and says the cut
    omni file_status /path/a.pdf /path/b.png
    omni tools            # the tool list
    omni <tool> --help    # a tool's flags, from its schema
    omni skill            # SKILL.md
    --json                # the raw MCP result instead of text

Exit codes: 0 done, 1 fix the command, 2 Omni unavailable, 130 interrupted.
