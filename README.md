<div align="center">

<a href="https://hanxiao.io/omni"><img src="site/omni/assets/omni-mascot.png" width="128" alt="Omni"></a>

# Omni

### Search your Mac by meaning

Documents, photos, audio and video. **All on your Mac's GPU or Neural Engine (ANE).**

```sh
brew install omni
```

**[Download](https://hanxiao.io/omni)** &nbsp;·&nbsp; **[Films](https://hanxiao.io/omni/films/)** &nbsp;·&nbsp; **[Guides](https://hanxiao.io/omni/guides/)** &nbsp;·&nbsp; **[Help](https://hanxiao.io/omni/help/)** &nbsp;·&nbsp; **[For agents](https://hanxiao.io/omni/llms.txt)** &nbsp;·&nbsp; **[NeurIPS workshop paper](https://arxiv.org/abs/2608.05543)** &nbsp;·&nbsp; **[Blog post](https://jina.ai/news/omni-for-mac-on-device-search-across-text-images-audio-and-video/)** &nbsp;·&nbsp; **[Sponsor](https://github.com/sponsors/hanxiao)**

<br>

<a href="https://hanxiao.io/omni">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/demo-dark.webp">
  <img src="docs/assets/readme/demo-light.webp" width="800" alt="Typing rowing boats on a lake into Omni: photos of boats and a Manet appear as the words are typed">
</picture>
</a>

</div>

<br>

Omni for Mac (`omni-macos`) is a free, open source app for semantic search over your own files. It works
beside Spotlight: Spotlight finds names and words, Omni finds documents, code, scans, photos, recordings and
videos by what is in them. It is also a local MCP server and a command line, so Claude Code, Codex and Cursor
can search the same index. [How it compares with similar apps](https://hanxiao.io/omni/guides/local-ai-file-search-mac/).

## Installation

`brew install omni`, or download the DMG from [hanxiao.io/omni](https://hanxiao.io/omni) or from
[Releases](https://github.com/hanxiao/omni-macos/releases) and drag Omni to Applications. Omni runs
on Apple silicon with macOS 14 or later, and updates itself. The app is in English, 简体中文, 繁體中文, 日本語,
한국어, Deutsch, Français and Español: it follows the Mac's language, or the one chosen in Settings > General.

On first launch Omni downloads the embedding model (Nano, 0.4 GB, or Small, 1.3 GB; its part for sound, 0.8 GB, once a
folder holds a recording or a video) and, optionally, the OCR model (4.5 GB) and the decision model (16.1 GB) from the
releases of this repository. Indexing and search then work with the network off.

## Films

Ten films of about a minute. Each shows one feature in the app and explains the design behind it. Also on
[YouTube](https://www.youtube.com/playlist?list=PLGm54pCky7lc).

<p align="center">
  <a href="https://hanxiao.io/omni/films/search-your-mac-by-meaning/"><img src="docs/assets/readme/films/search-your-mac-by-meaning.webp" width="800" alt="Film: Search your Mac by meaning"></a>
</p>

<table>
  <tr>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/search-inside-videos-and-recordings/"><img src="docs/assets/readme/films/search-inside-videos-and-recordings.webp" alt="Film: Search inside videos and recordings"></a><br><b><a href="https://hanxiao.io/omni/films/search-inside-videos-and-recordings/">Search inside videos and recordings</a></b><br>Describe a scene or a sentence, and open the film where it happens.</td>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/no-vector-database/"><img src="docs/assets/readme/films/no-vector-database.webp" alt="Film: No vector database"></a><br><b><a href="https://hanxiao.io/omni/films/no-vector-database/">No vector database</a></b><br>Every passage read for every question, at one bit a number.</td>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/an-index-that-keeps-up/"><img src="docs/assets/readme/films/an-index-that-keeps-up.webp" alt="Film: An index that keeps up"></a><br><b><a href="https://hanxiao.io/omni/films/an-index-that-keeps-up/">An index that keeps up</a></b><br>Save a file and search for the sentence you just wrote.</td>
  </tr>
  <tr>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/scans-into-markdown/"><img src="docs/assets/readme/films/scans-into-markdown.webp" alt="Film: Scans into Markdown"></a><br><b><a href="https://hanxiao.io/omni/films/scans-into-markdown/">Scans into Markdown</a></b><br>Headings, tables and formulas, written out beside the page.</td>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/a-folder-as-a-map/"><img src="docs/assets/readme/films/a-folder-as-a-map.webp" alt="Film: A folder as a map"></a><br><b><a href="https://hanxiao.io/omni/films/a-folder-as-a-map/">A folder as a map</a></b><br>Files about the same thing become a place, with a name.</td>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/rewind-your-screen/"><img src="docs/assets/readme/films/rewind-your-screen.webp" alt="Film: Rewind your screen"></a><br><b><a href="https://hanxiao.io/omni/films/rewind-your-screen/">Rewind your screen</a></b><br>Describe what you saw on Tuesday and go back to it.</td>
  </tr>
  <tr>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/search-for-your-agents/"><img src="docs/assets/readme/films/search-for-your-agents.webp" alt="Film: Search for your agents"></a><br><b><a href="https://hanxiao.io/omni/films/search-for-your-agents/">Search for your agents</a></b><br>Claude Code, Codex and Cursor get the page and the passage.</td>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/linked-macs/"><img src="docs/assets/readme/films/linked-macs.webp" alt="Film: One search, every Mac"></a><br><b><a href="https://hanxiao.io/omni/films/linked-macs/">One search, every Mac</a></b><br>Six digits link two Macs. Each keeps its own index.</td>
    <td width="33%" valign="top"><a href="https://hanxiao.io/omni/films/search-on-the-neural-engine/"><img src="docs/assets/readme/films/search-on-the-neural-engine.webp" alt="Film: On the Neural Engine"></a><br><b><a href="https://hanxiao.io/omni/films/search-on-the-neural-engine/">On the Neural Engine</a></b><br>Under half the energy, and a free GPU.</td>
  </tr>
</table>

## Features

### Cross-modal search

We ported `jina-embeddings-v5.1-omni-nano` to MLX-Swift and run it in-process on the GPU. A query
written in natural language ranks files of every kind in one list, and the list updates while the
query is typed. The index follows the file system: additions, edits, renames and deletions are
indexed as they happen.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/search-dark.webp">
  <img src="docs/assets/readme/search-light.webp" alt="The Omni window: one query answered by papers at their pages, a recording, a scanned page, source files at their lines and a video">
</picture>

| Kind | Formats |
| --- | --- |
| Text and code | Markdown, plain text, LaTeX, JSON, YAML, HTML, CSV, TSV, source files |
| Documents | PDF, RTF, DOC, DOCX, ODT, Pages, Keynote |
| Slides and spreadsheets | PPTX, XLSX, Numbers |
| Images | PNG, JPEG, HEIC, WebP, GIF, TIFF, BMP |
| Audio | MP3, WAV, M4A, AAC, FLAC, OGG, AIFF, CAF |
| Video | MP4, MOV, M4V, MKV, WebM, AVI, MPEG |

Sources are folders and the Apple Photos library, as a whole or by album.

### Passages

A text result reports the page or the line of the passage that matched the query and shows the
passage under the file name. Opening the result opens the document at that passage: a PDF opens in
Preview at the page with the phrase highlighted, a source file opens in the editor at the line, and
a recording opens in QuickTime Player at the matched segment.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/passages-dark.webp">
  <img src="docs/assets/readme/passages-light.webp" alt="A paper opened to its passages, each with its page, above source files at their lines">
</picture>

### Search by file

A file dropped on the search field becomes the query. An image retrieves similar pictures, video
frames and scanned pages, and a document retrieves related text. Find Similar in the context menu
of a result starts the same search from an indexed file. Copies of one file are grouped into a
single result.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/similar-dark.webp">
  <img src="docs/assets/readme/similar-light.webp" alt="Find Similar on a photo of a jetty at sunset: the nearest pictures in a grid, each with its score and tags">
</picture>

### Filters

Qualifiers typed into the search field become tokens that narrow the result list. A leading minus
negates a qualifier, as in `-type:audio`.

| Qualifier | Example | Scope |
| --- | --- | --- |
| `type:` | `type:image,video` | File kinds |
| `ext:` | `ext:pdf` | File extension |
| `in:` | `in:Documents/Taxes` | Folder, by sidebar name or by path |
| `filename:` | `filename:invoice` | Words in the file name |
| `date:` `after:` `before:` | `date:month` `after:60d` `after:2026-09 before:2026-11-15` | Modification date |
| `tag:` | `tag:beach` | Image tags generated at index time |
| `score:` | `score:50%` | Relevance floor |
| `sort:` | `sort:date` | Order by relevance, name or date |

### Slides and spreadsheets

A PowerPoint presentation is indexed one slide at a time, by the text on the slide and by a
rendered picture of it. A workbook is indexed by row ranges that keep the header row. A result points to a location
such as `Slide 3` or `Guests A12:E21`.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/office-dark.webp">
  <img src="docs/assets/readme/office-light.webp" alt="A workbook at the cell ranges that matched, above a Numbers sheet and a slide of a deck">
</picture>

### OCR

The OCR workspace transcribes scanned PDFs and images to Markdown with `jina-ocr-v1`, which also
runs in-process. It shows the page, the Markdown source and the rendered result side by side, and
the transcript is saved or copied as Markdown. A scanned PDF in an indexed folder is embedded page
by page as images, so a description of a page finds it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/ocr-dark.webp">
  <img src="docs/assets/readme/ocr-light.webp" alt="The OCR workspace: a scanned page, its Markdown transcript and the rendered result">
</picture>

### Decisions

`jina-decision-v1` is an optional download of 16 GB for Macs with 32 GB of memory or more. Given a
text or JSON and questions about it, it returns a probability for every answer: yes or no, one of a
set of options, or a level on a scale. It is for agents and scripts that check a command before
running it, screen a page for injected instructions, route a ticket or rank a list by a question.
[docs/DECISION.md](docs/DECISION.md) has the request format and the measurements.

### Folder map

Right-click a folder and choose Show Map to see its files laid out by meaning. Files about the same
thing form a place. The model names each place in a word of its own vocabulary and puts the file that
fits the word best above it. Zoom in for the places inside a place, or click a file for the ten
nearest to it. The layout is UMAP over the embeddings the index already holds.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/folder-map-dark.webp">
  <img src="docs/assets/readme/folder-map-light.webp" alt="A folder as a map: islands of files with places on them, each named and with a picture">
</picture>

### Screenshots and clipboard history

Both sources are opt-in. With screenshots enabled, Omni records the desktop while the Mac is in use
and stores the shots as HEVC video. A timeline replays a day, and a search finds a moment by what
was on screen. Drag over any part of a shot to search by it, transcribe it or copy it. With clipboard
history enabled, copied text and images are stored as files and indexed. Both keep 30 days by default.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/timeline-dark.webp">
  <img src="docs/assets/readme/timeline-light.webp" alt="The screenshot timeline of one day, with the shot under the playhead">
</picture>

### Linked Macs

File > Link a Mac pairs two Macs running Omni with a six-digit code. A search on one Mac then also
runs on the linked Mac, on its index and its hardware, and the files it returns open locally. Its
screenshot timeline opens here too, and its clipboard history where that Mac allows it. Macs
discover each other on the local network, over direct Wi-Fi, or connect by address over a VPN, and
Omni uses the connection that measures best. A Mac linked with two others can connect them
(Relay for linked Macs, in Settings) without being able to read what they send. A Mac shares from
another network only when its Allow from Other Networks is on. The link uses TLS 1.3 with keys pinned
at pairing. Settings > Linked Macs draws the Macs and the way to each, and what each allows the other.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/linked-macs-dark.webp">
  <img src="docs/assets/readme/linked-macs-light.webp" width="440" alt="Settings, Linked Macs: a MacBook Air, a Mac Studio that relays and a MacBook Pro reached through it, lights moving along the lines between them">
</picture>

### Neural Engine (ANE)

Omni runs on the GPU by default. Settings > Models > Use the Neural Engine (ANE) moves
embedding to the Neural Engine and the index scan to the CPU, which leaves the GPU to other
applications. Indexing text then takes 20 to 45% of the energy. An M4 reads 23,400 tokens a second
instead of 12,800; an M3 Ultra, whose GPU is much larger, 41,900 instead of 80,600, and the whole Mac
draws 39 W above idle instead of 180 W. Images are slower than on the GPU of a Pro or Ultra chip.
[Every Mac measured](https://hanxiao.io/omni/benchmarks/).

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme/models-dark.webp">
  <img src="docs/assets/readme/models-light.webp" width="400" alt="Settings, Models: the embedding model and the Neural Engine (ANE) switch above tagging, OCR and the decision model">
</picture>
</p>

## Agents

Omni serves the index to agents through one set of tools with three transports: the `omni` command
line, MCP and HTTP. How that differs from [other MCP servers for local files](https://hanxiao.io/omni/guides/mcp-server-local-files-mac/).

```sh
omni search "invoice from february" --top-k 5                       # command line
omni upgrade                                                        # the latest version, from a terminal
claude mcp add --scope user omni -- /Applications/Omni.app/Contents/Helpers/omni mcp   # MCP
curl 127.0.0.1:51234/v1/search -d '{"query": "invoice from february", "top_k": 5}'   # HTTP, once it is on
```

The `omni` command ships inside the app, at `/Applications/Omni.app/Contents/Helpers/omni`, and reaches
it over a private socket, so it needs no server and no token. `brew install omni` puts it on the PATH. After
an install from the DMG it is not there: Settings > Serving > Install links it into `/usr/local/bin`, and
until then the full path does the same. `omni mcp` is the MCP server on stdin and stdout, and needs nothing
turned on either.

The HTTP API is off in a new install. Serve Omni over HTTP, in Settings > Serving, turns it on at
`127.0.0.1:51234`, with the MCP endpoint at `/mcp` (`claude mcp add --scope user --transport http omni
http://127.0.0.1:51234/mcp`). The same page shows the SKILL.md that `omni skill` prints for agents.

Claude Desktop, which starts its servers as commands, takes `omni mcp`: open `omni-mcp-<version>.mcpb`
from the [latest release](https://github.com/hanxiao/omni-macos/releases/latest), or copy the lines
under Settings > Serving > MCP. Codex and Cursor start the same command:
[how to connect each agent](https://hanxiao.io/omni/guides/search-mac-files-from-claude-codex-cursor/).

As a plugin or a skill:

```sh
# Claude Code
claude plugin marketplace add hanxiao/omni-macos --sparse .claude-plugin plugins
claude plugin install omni-macos@omni-macos

# Codex
codex plugin marketplace add hanxiao/omni-macos --sparse .agents --sparse plugins

# agents that read SKILL.md (it asks which; without a terminal, add --agent claude-code -y)
npx skills add hanxiao/omni-macos
```

`--sparse` fetches the plugin alone, about 1 MB. Without it, a copy of this whole repository stays on your disk.

| Tool | Function |
| --- | --- |
| `search` | Ranks indexed files by meaning, with filters, paging and a sheet of the picture results |
| `search_inline` | Ranks passages within given files or folders |
| `read_file` | Reads an indexed file by page, line or offset, and returns an image or a PDF page as a picture |
| `file_status` | Reports whether files are indexed and current |
| `ocr` | Transcribes a scanned PDF or an image to Markdown |
| `tag_image` | Returns descriptive tags for images |
| `decide` | Answers questions about a given text: yes or no, one of your options, or a score |
| `list_sources` `add_source` `pause_source` `remove_source` | Manage the indexed folders and Photos albums |
| `get_linked_file` | Copies a file from a linked Mac |

The HTTP API adds embedding endpoints in the OpenAI, Jina, Cohere and Gemini request formats, OCR at
`/v1/ocr` and `/v1/chat/completions`, and decisions at `/v1/decisions`. Shortcuts, Siri and the
Services menu provide Search Files by Meaning, Search in Omni and Find Similar in Omni.

## Privacy

Embedding, OCR, indexing and search run on the Mac, and the index is stored in
`~/Library/Application Support/Omni`, as is the search history, agents' searches included, for a
month unless you change that. Network access is used for the model download, the update
check, Linked Macs and, when sharing is turned on, benchmark results. There is no account and no
analytics.

## Build

```bash
brew install xcodegen
export OMNI_TEAM_ID=XXXXXXXXXX   # Apple Team ID; a free account works for local builds
./Scripts/build-app.sh           # see the script header for the reason a bare xcodebuild fails
```

Releases are built with Xcode 27 and its Metal Toolchain. The app downloads its models, and
`OMNI_MODEL_DIR` points it at a local copy. `make test` runs the suite, including numeric parity
with Python reference fixtures.

## Citation

```bibtex
@inproceedings{xiao2026omnimacos,
  title     = {omni-macos: On-Device Omni-Modal Search on Apple Silicon},
  author    = {Xiao, Han},
  booktitle = {NeurIPS 2026 Workshop on On-Device Intelligence},
  year      = {2026},
  eprint    = {2608.05543},
  archivePrefix = {arXiv},
  url       = {https://arxiv.org/abs/2608.05543}
}
```

## License

[Apache 2.0](LICENSE). Model weights are under the upstream Jina license (CC-BY-NC-4.0);
for commercial use of the models, [ask Jina AI](https://jina.ai/contact-sales/).
The photos in the folder map are from COCO, [CC BY 2.0](Tools/readme/map-photos.tsv).
