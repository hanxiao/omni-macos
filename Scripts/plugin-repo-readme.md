# Omni for Mac

Search the files on your Mac by meaning. Ask for "the contract with the termination clause" or "a photo of the whiteboard" and Claude gets paths, each with the passage that matched and its page, line, slide, cells or time. It covers documents, code, scanned PDFs, spreadsheets, slides, photos, recordings and videos, in any language.

The plugin is one skill, for searching and reading. It installs nothing and does not change which folders Omni indexes.

## What it needs

- A Mac with Apple silicon and macOS 14 or later.
- [Omni](https://hanxiao.io/omni/), a free and open source app that you install yourself. Open it once, let it download its search model (0.4 GB) and add the folders Claude may search.

## Try it

- "Find the contract with the termination clause and tell me which page it is on."
- "Which of my photos show a whiteboard?"
- "Where in my recordings do we talk about the launch date?"

## What it does with your files

- Indexing and search run on your Mac. What Claude then reads goes to its model, like anything else you show it, so add only folders it may read.
- The skill runs one program, Omni's own command in `/Applications/Omni.app`, and only the parts of it that search and read. It opens Omni when it is closed. The plugin contains no code and holds no keys.
- Searches stay on this Mac, also when you have linked other Macs in Omni.
- If you have Omni record screenshots, they can be found too. Clipboard history is never shown to agents.
- Claude's searches are kept in Omni's history on the Mac, for a month unless you change that or turn it off in Settings > History.

[What Omni uses the network for](https://hanxiao.io/omni/#privacy)

## Links

- [Help](https://hanxiao.io/omni/help/)
- [Source](https://github.com/hanxiao/omni-macos), Apache 2.0. The model weights are CC BY-NC 4.0.
- [Problems and questions](https://github.com/hanxiao/omni-macos/issues)
