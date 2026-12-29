# Omni

Search the files on your Mac by meaning, from Claude Code, Cowork or Codex. Ask for "the contract with the termination clause" or "a photo of the whiteboard" and the agent gets paths, each with the passage that matched and its page, line, slide, cells or time. It covers documents, code, scanned PDFs, spreadsheets, slides, photos, recordings and videos, in any language.

The plugin holds a skill that uses the `omni` command, and the same tools as a local MCP server for apps that cannot run a command.

## What it needs

- A Mac with Apple silicon and macOS 14 or later.
- [Omni](https://hanxiao.io/omni/), a free and open source app: `brew install omni`. Open it once, let it download its search model (0.4 GB) and add the folders the agent may search.

## Install the plugin

For Claude Code:

```
claude plugin marketplace add hanxiao/omni-macos --sparse .claude-plugin plugins
claude plugin install omni-macos@omni-macos
```

For Codex:

```
codex plugin marketplace add hanxiao/omni-macos --sparse .agents --sparse plugins
```

`--sparse` fetches the plugin alone, about 1 MB. Without it, a copy of the whole repository stays on your disk.

For any other agent that reads skills: `npx skills add hanxiao/omni-macos`.

## Try it

- "Find the contract with the termination clause and tell me which page it is on."
- "Which of my photos show a whiteboard?"
- "Where in my recordings do we talk about the launch date?"

## What it does with your files

Indexing and search run on the Mac. What the agent then reads goes to its model, like anything else you show it, so add only folders it may read. The plugin starts no program but Omni's own command in `/Applications/Omni.app`, sends nothing anywhere itself and holds no keys. The agent's searches are kept in Omni's history on the Mac, for a month unless you change that or turn it off in Settings > History. Clipboard history is never shown to agents.

`add_source`, `pause_source` and `remove_source` change which folders are indexed. The skill tells the agent to use them only when asked.

## Links

- [How to connect other agents](https://hanxiao.io/omni/guides/search-mac-files-from-claude-codex-cursor/)
- [Source](https://github.com/hanxiao/omni-macos), Apache 2.0. The model weights are CC BY-NC 4.0.
- [Problems and questions](https://github.com/hanxiao/omni-macos/issues)
