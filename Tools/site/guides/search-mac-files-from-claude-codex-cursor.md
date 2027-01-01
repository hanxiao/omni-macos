title: Let Claude, Codex or Cursor search the files on your Mac
h1: Let your agent search your files
description: How to give Claude Code, Claude Desktop, Codex or Cursor a search over the files on your Mac by meaning, over MCP or a command line, and what the agent then sees.
short: One local search for Claude, Codex, Cursor and scripts.
date: 2026-12-26

An agent on your Mac can list folders and look for exact words. It cannot look for “the contract with the termination clause” in ten thousand files, and it has no way to search photos or recordings. Omni keeps an index of the folders you choose and gives agents one semantic search over all of it, on the Mac, as an MCP server or a command line. How it differs from other [MCP servers for local files](https://hanxiao.io/omni/guides/mcp-server-local-files-mac/).

## Connect it

First install Omni with `brew install omni`, open it once and add the folders the agent may search. Then:

**Claude Code, as a skill.** No server and nothing to turn on. The skill tells Claude to use the `omni` command, by its full path inside the app.

```
mkdir -p ~/.claude/skills/search-mac-files
curl -fsSL https://hanxiao.io/omni/SKILL.md -o ~/.claude/skills/search-mac-files/SKILL.md
```

**Claude Code, over MCP.** Nothing to turn on here either:

```
claude mcp add --scope user omni -- /Applications/Omni.app/Contents/Helpers/omni mcp
```

Over HTTP instead, turn on Serve Omni over HTTP in Settings > Serving first. It is off in a new install. Then `claude mcp add --scope user --transport http omni http://127.0.0.1:51234/mcp`. `--scope user` adds it for every project, not only the folder you are in.

**Claude Desktop.** Download `omni-mcp-<version>.mcpb` from the [latest release](https://github.com/hanxiao/omni-macos/releases/latest) and double-click it. Omni does not have to be serving.

**Codex.**

```
codex mcp add omni -- /Applications/Omni.app/Contents/Helpers/omni mcp
```

**Cursor, and other clients with an `mcp.json`.** In `~/.cursor/mcp.json`:

```
{
  "mcpServers": {
    "omni": { "command": "/Applications/Omni.app/Contents/Helpers/omni", "args": ["mcp"] }
  }
}
```

**Scripts.** `omni search "invoice from february" --json`, or `POST http://127.0.0.1:51234/v1/search` with Serve Omni over HTTP on. `brew install omni` puts `omni` on the PATH; after an install from the DMG, Settings > Serving > Install does, and until then it is `/Applications/Omni.app/Contents/Helpers/omni`.

Or let the agent do it: tell it to read [llms.txt](https://hanxiao.io/omni/llms.txt).

## What it can do then

- “Find my notes about the Lisbon trip” returns paths, each with the passage that matched and its page, line, slide, cells or time.
- “Which of these contracts can be ended early?” It searches, then reads the pages it needs with `read_file`, which opens PDF, Word, Pages, Keynote, PowerPoint, Excel and Numbers files.
- “Find a photo of the whiteboard” returns the pictures as one sheet it can look at.
- “What did I change yesterday afternoon?” A search with two times and no words lists the files changed in between.
- `ocr` turns a scan into Markdown, and `get_linked_file` fetches a file from another Mac you have linked.

All the tools are in the [help](https://hanxiao.io/omni/help/#which-mcp-tools-are-available).

## How well it works

We gave Claude 24 questions whose answers are inside files, with Omni’s tools only. When a search also returned the passage that matched and files could be read by page, it answered 23 of them, against 16 without. The search itself takes 6 to 16 milliseconds on an index of 946,568 passages, [depending on the Mac](https://hanxiao.io/omni/benchmarks/).

## What to know before

- The search runs on your Mac. What the agent then reads goes to the company behind its model, like anything else you show it. Add only folders it may read.
- An agent can also add a folder to the index or remove one. The instructions it gets say to do that only when asked.
- Clipboard history is never shown to agents. Screenshots are, if you have turned them on.
- The server answers this Mac only. Access from the local network has to be turned on and always needs a token.
- Something it cannot find may just not be indexed yet. Agents can ask with `file_status`.
