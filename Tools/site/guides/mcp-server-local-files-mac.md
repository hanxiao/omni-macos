title: MCP server to search local files on a Mac by meaning
h1: An MCP server for the files on your Mac
description: Four local MCP servers that let Claude, Codex or Cursor find files on a Mac: Filesystem, Desktop Commander, QMD and Omni. What each can search, and how to add one.
short: Filesystem, Desktop Commander, QMD and Omni compared.
date: 2026-12-28

Most MCP servers for local files let an agent open a file it can already name. Finding the file is a different job. These four run on your Mac, are free, and find different things.

## What each one searches

| Server | Finds a file by | Reads | Can change files |
| --- | --- | --- | --- |
| [Filesystem](https://github.com/modelcontextprotocol/servers/tree/main/src/filesystem) | Its name | Text, and media as it is | Yes |
| [Desktop Commander](https://github.com/wonderwhy-er/DesktopCommanderMCP) | Its name, or words in text, Word and Excel files | Text, PDF, Word, Excel | Yes, and runs commands |
| [QMD](https://github.com/tobi/qmd) | Keywords and meaning | Markdown, notes and code | No |
| [Omni](https://hanxiao.io/omni/) | Meaning, a code or name in it, or a picture | Documents, slides, sheets, scans, photos, audio, video | No |

From each project’s README on December 28, 2026.

They go together. An agent can find the contract with Omni and edit your notes about it with Filesystem.

## Add Omni {steps}

1. Install it with `brew install omni`, open it once and add the folders the agent may search.
2. Claude Desktop: open `omni-mcp-<version>.mcpb` from the [latest release](https://github.com/hanxiao/omni-macos/releases/latest).
3. Codex: `codex mcp add omni -- /Applications/Omni.app/Contents/Helpers/omni mcp`
4. Claude Code: `claude mcp add omni -- /Applications/Omni.app/Contents/Helpers/omni mcp`
5. Cursor and others: the same command, `omni mcp`, in their `mcp.json`.

The client starts `omni mcp`, which reaches the app over a private socket, so nothing listens on the network. There is an HTTP server too, off until you turn it on.

## What the agent gets

- `search` returns paths with the passage that matched and its page, line, slide, cells or time. Picture results come as one sheet the model can look at.
- `read_file` opens a result at that place, in PDF, Word, Pages, Keynote, PowerPoint, Excel and Numbers files too.
- `search_inline` ranks passages inside files it already has, and `ocr` turns a scan into Markdown.
- `file_status` says whether a file is indexed, so “not found” can be told from “not read yet”.

All of them are in [the README](https://github.com/hanxiao/omni-macos#agents), and each client’s setup is in [the guide for agents](https://hanxiao.io/omni/guides/search-mac-files-from-claude-codex-cursor/).

## Does it help an agent?

We gave Claude 24 questions whose answers are inside files, with Omni’s tools only. When a search also returned the passage that matched and files could be read by page, it answered 23 of them, against 16 without.

## Before you connect one

- The search is local, but what the agent then reads goes to the company behind its model. Add only folders it may read.
- Text in a file can try to give the agent orders. A server that can also write files or run commands makes that worse, so leave confirmation on.
- For notes in Markdown alone, QMD is smaller and enough.
