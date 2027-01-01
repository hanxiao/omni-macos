# Omni: search your Mac by meaning

Documents, photos, audio and video. All on your Mac's GPU or Neural Engine (ANE).

Free and open source. v0.23.1, for Apple silicon and macOS 14 or later. Download: https://hanxiao.io/omni/Omni-0.23.1.dmg. Source: https://github.com/hanxiao/omni-macos

## Results point to the place in the file

Open one and you are there: Preview on the page with the words highlighted, your editor on the line, QuickTime Player at the second.

| Kind | Formats | A result says |
| --- | --- | --- |
| Text and code | Markdown, plain text, LaTeX, JSON, YAML, HTML, CSV, source files | Line 340 |
| PDF | With text, scanned, or both in one file | Page 6 |
| Slides | PowerPoint, by the words and by how the slide looks | Slide 4 |
| Spreadsheets | Excel, Numbers | Guests A12:E21 |
| Documents | Word, Pages, Keynote, RTF, ODT | The passage that matched |
| Video | MP4, MOV, M4V, MKV, WebM, AVI, MPEG | Frame at 0:47 or Speech at 1:00 |
| Audio | MP3, WAV, M4A, AAC, FLAC, OGG, AIFF, CAF | Audio at 2:10 |
| Pictures | PNG, JPEG, HEIC, WebP, GIF, TIFF, BMP, and your Photos library | The picture, with tags for what is in it |

## What else it does

- Search with a file: Drop a file on the search field, or choose Find Similar on a result. One photo of a sunset finds the others.
- Turn scans into Markdown: The page, its Markdown and the finished text side by side, tables and formulas included. This page took an M3 Ultra three seconds.
- Go back to what was on screen: Turn on Screenshots and Omni keeps your last 30 days on a timeline you can scrub or search. Drag over part of a shot to search by it. It is off until you turn it on.
- See a folder as a map: Files about the same thing form a place, and Omni names it. Zoom in for the places inside it, or click a file for the ten most like it.

- Filters: Type `type:image`, `in:Documents`, `date:month` or `-ext:pdf` among your words.
- Always current: New, changed, renamed and deleted files are picked up as they happen.
- Copies: Identical and near-identical files stack into one result.
- Folders: Browse, sort, Quick Look and drag files out as you do in Finder.
- Shortcuts, Siri: Search from a shortcut, by voice, or on text selected in any app.
- Clipboard: What you copied, kept and searchable, if you turn it on.
- Neural Engine: One switch moves indexing from the GPU to the Neural Engine (ANE): text takes 20 to 45% of the energy, and the GPU stays free.
- Decisions: An optional model that answers yes or no, picks an option or scores a text.

## Ten films, a minute each

Each shows one thing Omni does, in the app, and explains the design behind it.

- [Search your Mac by meaning](https://hanxiao.io/omni/films/search-your-mac-by-meaning/) (0:57): A photo, a page, a voice and a scene, each found by describing it. Omni is a free, open source Mac app that finds photos, PDF pages, voice memos and video scenes by describing them. One model on the Mac reads them all.
- [Search inside videos and recordings](https://hanxiao.io/omni/films/search-inside-videos-and-recordings/) (1:10): Describe a scene or a sentence, and open the film where it happens. Find a scene in a video or something said in a voice memo by describing it. How Omni indexes film and sound on a Mac, without making a transcript.
- [No vector database](https://hanxiao.io/omni/films/no-vector-database/) (1:09): Every passage read for every question, at one bit a number. How Omni searches almost a million passages in 9 ms on an M4 Pro without a vector database: rotate the embeddings, keep one bit per dimension, scan them all.
- [An index that keeps up](https://hanxiao.io/omni/films/an-index-that-keeps-up/) (1:04): Save a file and search for the sentence you just wrote. Change a sentence and save: Omni reads one passage again. Content-defined chunking, content hashes and indexing that yields to your search, explained.
- [Scans into Markdown](https://hanxiao.io/omni/films/scans-into-markdown/) (1:07): Headings, tables and formulas, written out beside the page. Turn a scanned PDF into Markdown on a Mac, offline: tables, formulas and headings beside the page. How speculative decoding makes the OCR model faster.
- [A folder as a map](https://hanxiao.io/omni/films/a-folder-as-a-map/) (1:07): Files about the same thing become a place, with a name. See what is in a folder before you open it: Omni lays files out by meaning with UMAP and names each place in one word. How the map is made, on the Mac.
- [Rewind your screen](https://hanxiao.io/omni/films/rewind-your-screen/) (1:01): Describe what you saw on Tuesday and go back to it. A private screen history for the Mac: Omni keeps your screen as video, on the Mac only, and finds a moment by what was on it. Off until you turn it on.
- [Search for your agents](https://hanxiao.io/omni/films/search-for-your-agents/) (1:00): Claude Code, Codex and Cursor get the page and the passage. Give Claude Code, Codex or Cursor local semantic search over your Mac: files, pages, photos and recordings through MCP, a command line or HTTP.
- [One search, every Mac](https://hanxiao.io/omni/films/linked-macs/) (0:54): Six digits link two Macs. Each keeps its own index. Search all your Macs at once: link them with six digits, and each searches its own index. TLS 1.3, no server in between, and what the six digits prove.
- [On the Neural Engine](https://hanxiao.io/omni/films/search-on-the-neural-engine/) (1:18): Under half the energy, and a free GPU. Omni moves its embedding model to the Apple Neural Engine: indexing text takes 20 to 45% of the energy it takes on the GPU. Fixed shapes, 16 bits, and the results.

## Your agents get the same search

Claude Code, Codex or any other agent can search your files, read them at a page or a line, and transcribe scans.

- Ask your agent to set it up: `Read https://hanxiao.io/omni/llms.txt and set up Omni as your local file search.`
- Command line, for any shell or agent: `omni search "invoice from february" --top-k 5`
- MCP, for Claude Code and other clients: `claude mcp add --scope user omni -- /Applications/Omni.app/Contents/Helpers/omni mcp`
- HTTP: `curl 127.0.0.1:51234/v1/search -d '{"query": "invoice from february"}'`
- A skill file, for agents that read them: `omni skill`

Settings > Serving puts `omni` on your PATH and turns on HTTP. The HTTP server also speaks the OpenAI, Jina, Cohere and Gemini embedding formats.

- `search`: Ranks files by meaning, with filters and paging.
- `search_inline`: Ranks passages inside the files or folders you name.
- `read_file`: Reads a file by page, line or offset. An image comes back as a picture.
- `file_status`: Says whether files are indexed and current.
- `ocr`: Transcribes a scan or an image to Markdown.
- `tag_image`: Says what is in an image, in a few words.
- `decide`: Answers yes or no, picks an option or scores a text. Needs the decision model.
- `get_linked_file`: Copies a file from a linked Mac.
- `list_sources`: Lists the indexed folders and Photos albums.
- `add_source`: Adds one. `pause_source` and `remove_source` do the rest.

## What uses the network

Indexing, search, tagging and OCR run on the Mac. There is no account and no analytics. The network is used for this, and for nothing else.

| When | What |
| --- | --- |
| First launch | Downloads the search model: 0.4 GB, or 1.3 GB for the larger one. Its part for sound, 0.8 GB, follows once a folder holds a recording or a video. The OCR and decision models are optional downloads. |
| Once a day | Asks this site whether there is a newer version, and downloads it if you say so. |
| If you link a Mac | Your Macs talk to each other, encrypted, with keys pinned when you link them. |
| If you connect an agent | Omni answers it on the Mac. What a cloud agent reads, it takes to its own service, as with any file you give it. Its searches stay in Omni's history on the Mac, for a month unless you change that in Settings > General. |
| If you share a benchmark | Sends the timings and running conditions with your chip, memory and macOS version. Off by default. |

## Speed

The same benchmark on 5 Macs, on an index of 946,568 passages, Omni v0.25.2.

| Mac | Memory | Model | Photos indexed a second | Search with words | Search with a picture | Index one saved edit |
| --- | --- | --- | --- | --- | --- | --- |
| M3 Ultra | 512 GB | Nano | 57 | 6.0 ms | 27 ms | 8.2 ms |
| M4 Pro | 48 GB | Nano | 21 | 8.9 ms | 58 ms | 16 ms |
| M3 Pro | 18 GB | Nano | 13 | 12 ms | 90 ms | 19 ms |
| M4 | 16 GB | Nano | 10 | 14 ms | 110 ms | 22 ms |
| M2 | 16 GB | Nano | 9 | 16 ms | 176 ms | 34 ms |
| M3 Ultra | 512 GB | Small | 20 | 12 ms | 71 ms | 21 ms |

## Questions

### Getting started

**What is Omni?** A native macOS app that finds files by what is in them. A model on your Mac turns text, PDFs, Office files, images, audio and video into vectors in one space, and a search ranks files by how close they are to what you typed. Linked Macs extends the same search to your other Macs running Omni.

**How is Omni different from Spotlight?** Spotlight is quick at app names, file names and exact words. Omni compares the meaning of what you type with what is in each file, so it finds a photo by what it shows, a recording by what is said in it and a note written in another language, and it names the page, line or moment. The two work side by side.

**Which Macs does Omni run on?** Any Mac with Apple silicon (M1 or later) on macOS 14 or later. The optional decision model needs 32 GB of memory or more.

**Can I install Omni with Homebrew?** Yes: brew install omni. It is the same app as in the disk image, and it updates itself the same way.

**How long does the first index take?** It depends on the Mac and the files. In the benchmark an M4 reads about 13 text files or 10 photos a second, so ten thousand photos take about 16 minutes; an M3 Ultra does the same in under three. You can search while it runs, and later passes only read what is new or changed.

**What does Omni cost?** Nothing. The code is open source under Apache 2.0. The model weights are under CC BY-NC 4.0, which covers non-commercial use.

**Can I use Omni at work?** The app itself, yes: Apache 2.0 allows any use. The models it downloads are under CC BY-NC 4.0, which covers non-commercial use only. For commercial use of the models, ask Jina AI for a licence: https://jina.ai/contact-sales/

**What does Omni download on first launch?** The embedding model from this project's GitHub releases, with Hugging Face as the fallback: Nano (0.4 GB) or Small (1.3 GB). The part that hears (0.8 GB) follows once a folder holds a recording or a video. The OCR model (4.5 GB) and the decision model (16.1 GB, for Macs with 32 GB of memory or more) are optional. A download that is interrupted continues where it stopped. All are stored in ~/Library/Application Support/Omni.

**How do I choose what gets indexed?** Click Add... in the sidebar's Index section and pick one or more folders, or your Photos library. New sources start indexing right away.

**Where is the list of keyboard shortcuts?** Help > Omni Keyboard Shortcuts, or ⌘/.

**How do I remove Omni?** Quit it and drag it from Applications to the Trash. The models, the index and the caches are in ~/Library/Application Support/Omni; delete that folder too. Your own files are never changed by indexing.

### Searching

**How do I search?** Press ⌘F to focus the search field and describe what you are looking for. Results update as you type; turn off Search as you type in Settings > General to search only on ↩.

**Does Omni also match file names?** Yes. When a query looks like a file name (it has an extension, or is a few uncommon words), matches from a file-name index are merged into the ranking. The filename: qualifier matches names explicitly.

**Can I search with a file or image instead of text?** Yes. Drag a file, image, or text onto the results area, paste one with ⌘V, or choose File > Search by File... (⇧⌘O). A "Searching by" chip shows the source; its X clears it.

**How do I find files similar to a result?** Select the result and press ⌥⌘F, or right-click and choose Find Similar. The chip then reads "Similar to".

**Why are some results stacked?** Identical copies of a file always collapse into one result, and near-identical files do too by default. Show N Copies expands a stack; turn off Stack near-identical results in Settings > General to stack only identical copies.

### Filters and query language

**Which key:value qualifiers can I type?** type: (image, video, audio, text, scanned), tag:, ext:, in: (a folder), filename:, date: (week, month, year, or 2026-09), after: and before: (60d, 2w, 3m, 1y, 2026-09, 2026-09-15), score: (for example 70%), and sort: (relevance, name, date). The rest of the text is the semantic query.

**How do I combine or exclude filters?** Separate values with commas (type:image,video) and prefix a minus to exclude (-type:audio, -in:~/Library). Repeated tag: or in: qualifiers match any of them. Quote values with spaces: in:"~/My Documents".

**How do I search for text that looks like a filter?** A qualifier needs a known key and a value right after the colon, so 12:30, URLs, and "type: theory" stay in the query. When the query does contain a qualifier, As Plain Query in the filter menu embeds the text exactly as typed.

**What does the filter menu do?** The funnel button next to the results filters by file type, folder, extension, date, and relevance, and writes the result back into the search field as qualifiers. Clear Filters resets them.

**Why do some searches show "No results above 50%"?** Only when Relevance in the filter menu is set to Only Strong Matches: a 50% floor, scaled per file type. Click Show N Weaker Matches, or set Relevance back to All.

### Working with results

**How do I open or preview a result?** ↩ or ⌘O opens the selection in its default app. Space or ⌘Y opens Quick Look.

**What is on a result's context menu?** Open, Quick Look, Transcribe, Find Similar, Generate Tags, Show in Finder (⇧⌘R), Copy Path (⌥⌘C), Share..., Move to Trash (⌘⌫), and Ignore Folder. Most are also in the File menu, where the shortcuts work.

**How do I change the view or sort order?** ⌘1 for gallery, ⌘2 for list. View > Sort By, or the toolbar, sorts by Relevance (default), Name, or Date Modified.

**What do "Page 3" or "Line 1240" on a result mean?** Where the best-matching passage is in the file: a page for PDFs, a slide for decks, a sheet and its cells for workbooks ("Guests A12:E21"), a line for text and code. In list view, a text result expands to show its matching passages. The percentage is cosine similarity, shown as 0-100%.

### Folders, Photos, and indexing

**What happens when I click a folder in the sidebar?** It opens a Finder-style browser of that folder's indexed files and scopes search to it. Double-click descends; Go > Enclosing Folder (⌘↑) goes up, and ⌘[ / ⌘] go back and forward.

**How do I search several folders at once?** Right-click a folder and choose Add to Search Scope, or type several in: qualifiers.

**How do I pause or remove a folder?** Right-click it: Pause Indexing stops indexing it and keeps its files searchable; Remove from Omni drops its files from the index. Removing a subfolder adds an ignore rule instead.

**Can Omni index my Apple Photos library?** Yes. Choose Add... and pick the Photos library, then index the whole library or selected albums. Photos and videos are indexed; items stored only in iCloud are counted in Settings > Storage as Photos in iCloud only.

**Is the index kept up to date?** Yes. Omni watches indexed folders with FSEvents and re-embeds only new or changed files. File > Update Index (⇧⌘I) runs a pass by hand.

**What happens when I rename or move an indexed folder?** Omni follows it to its new name or place and reuses the vectors it already has instead of indexing it again. A folder moved to the Trash is not followed.

**How are long documents and scanned PDFs handled?** Text is read up to 2 MB per file and split into chunks, all of which are indexed. A PDF with no text layer is indexed page by page as images, and so are the pages of a text PDF that its text does not carry, such as a scanned page or a full-page photo. A deck is indexed by each slide's words and picture, a workbook sheet by sheet.

**How do I exclude files or types?** Settings > Files turns whole file types on or off, chooses whether iCloud files that are not downloaded are skipped, and has minimum sizes per type and ignore rules in .gitignore syntax. A .omniignore file inside a folder applies its rules to that folder only.

### Linked Macs

**What are Linked Macs?** Federated search across your Macs. Link another Mac running Omni, and every search here also searches there, on that Mac's own index and GPU. Its results join yours as they arrive, and its folders, its Screenshots timeline and, where it allows it, its Clipboard appear in the sidebar under Linked Macs.

**How do I link a Mac?** Choose File > Link a Mac... on both Macs. On one, tick the other Mac in the list and click Link; it shows a six-digit code, which you type on the other. Tick several to link them in one go, each with its own code. A Mac on another network can be linked by its name or address, for example over Tailscale or another VPN you already use.

**Do linked Macs work on different networks?** Yes, in two ways. A VPN such as Tailscale can join them: Omni keeps every address of a linked Mac, so two Macs linked at home find each other over the VPN too. Or a third Mac linked with both can connect them: turn on Relay for linked Macs there, in Settings > Linked Macs. What a Mac shares from another network is off until you allow it: right-click the other Mac in the sidebar and choose Allow from Other Networks. It is on from the start for Macs you link over the VPN.

**Which connection do linked Macs use?** The one that measures best. Omni connects by whatever answers first, then times the other ways: the network both are on, direct Wi-Fi, an address on another network, or another linked Mac. Settings > Linked Macs shows the connection in use and lets you choose one.

**What is direct Wi-Fi, and does it slow my Wi-Fi?** Apple's Wi-Fi link from Mac to Mac, the one AirDrop uses. Omni uses it for two Macs near each other that can't connect over the network, as on Wi-Fi that keeps devices apart. Your Wi-Fi keeps working. While the link is up some of its packets wait up to a tenth of a second longer, and copying a large file over it slows other downloads. Omni looks for a few seconds each minute, and only while a linked Mac is not on your network.

**Is the link private?** No server of ours is involved. Macs find each other on the local network with Bonjour, over direct Wi-Fi, or by address, and talk over TLS 1.3 with each other's keys pinned when you link them. A Mac that relays for two others passes on data it can't read. The code proves nobody sat in the middle while you linked. A Mac accepts a link only while its own Link a Mac window is open, or from a Mac that one of its linked Macs vouches for. If you turn on Link relayed Macs without a code, any Mac linked with your relay can link with this one, so turn it on only among your own Macs.

**What can a linked Mac reach?** Only what you allow, per Mac: in Settings > Linked Macs, or right-click it in the sidebar for Allow Searching This Mac, Allow Opening Files, Allow Clipboard History and Allow from Other Networks. Allow Clipboard History is off until you turn it on. Beyond that it reaches only what is in this Mac's index: its files and its screenshots. Files opened from a linked Mac arrive as read-only copies.

**Do both Macs need the same model?** No. When both run the same model, their results are mixed into one list by score. Otherwise each linked Mac's results are listed as their own group under its name. Searching with a picture works too: each Mac reads it with its own model.

**What if a linked Mac is asleep or off?** It is left out. This Mac's results never wait for it, and a Mac that does not answer in time is skipped for that search. Its name dims in the sidebar, and Reconnect on its right-click menu tries again.

**How many Macs can I link?** There is no fixed limit. Each linked Mac searches its own index on its own GPU, so one search fans out to all of them at once.

**Do agents see linked Macs?** Yes. MCP search and omni search cover linked Macs by default, listing each Mac's results under its name; --macs picks some of them or none. get_linked_file copies a file from a linked Mac so an agent can read it. HTTP /v1/search stays on this Mac.

**How do I unlink a Mac?** Right-click it in the sidebar and choose Unlink.... Neither Mac can search the other until you link them again.

### Tags and the folder map

**What are image and video tags?** Short labels such as "cat, couch, crib", generated on your Mac while images and videos are indexed. Search them with tag:beach or exclude with -tag:beach. Turn tagging off in Settings > Models.

**What is the folder map?** Right-click a folder and choose Show Map to see its indexed files laid out by meaning. Files about the same thing form a place, which Omni names, with the file that fits the name best above it. Scroll or pinch to zoom: a place shows the places inside it, and near enough every file has its name. Click a file for the ten files nearest to it, double-click to open it. The map reads the index and embeds nothing.

### Transcription (OCR)

**What is the OCR workspace?** A mode that transcribes PDFs and images to Markdown on your Mac with the jina-ocr-v1 model: tables as HTML, formulas as LaTeX. Toggle it with the toolbar button or ⌥⌘O. Indexing pauses while a document is transcribed.

**How do I open a document to transcribe?** Drop a PDF or images on the workspace, paste an image, or press ⌘O. From search results, choose Transcribe (⌥⌘T).

**How do I save or share a transcript?** Save Markdown... (⌘S) writes a .md file, Copy Markdown (⇧⌘C) copies it, and Share... sends it.

**Can I search inside a transcript?** Yes. ⌘F finds text in the document; ⌘G and ⇧⌘G step through matches. Edit > Search for Selected Text (⌥⌘E) searches your index with the selection.

**Are transcripts cached?** Yes. Pages are saved as Markdown and reused until the file or the model changes. The cache location and switch are in Settings > Models.

### History and bookmarks

**How does search history work?** Settled searches appear in the sidebar under History, one row per day; today and yesterday start open. Clicking one re-runs it with its filters.

**How do I bookmark a search?** Press ⌘D or click the star in the toolbar. Bookmarks are pinned at the top of the sidebar and never pruned.

**How do I control what is recorded?** Settings > General, under History: Add searches to history (Automatically, When I press Return, or Only when I bookmark), Save serving history for agent and API searches, and Keep history for 3, 7 or 14 days, 1 month (the default), or forever. Clear... removes all recents and keeps bookmarks.

### Screenshots

**What does Screenshots do?** When you turn it on, Omni takes a picture of the desktop while you use the Mac and makes it searchable like any other screenshot, by what it shows and by the text on it. Click Screenshots in the sidebar to turn it on and to browse the shots on a timeline. It is off until you turn it on, and macOS asks once for Screen & System Audio Recording.

**When is a screenshot taken?** Every 5 seconds while you type, click or scroll, once more when you stop, then at longer intervals while the screen stays as it was. A screen that has not changed stores nothing. Every stored shot is on the timeline; only a shot that differs enough from the recent ones is added to the index.

**What is left out of screenshots?** Omni's own windows, the pointer, and the apps you add under Settings > Capture > Screenshots: their windows are not recorded, and no screenshot is taken while one of them is in front. Nothing is taken while the screen is locked, the screen saver runs or the display sleeps. A password field shows dots, and so does its screenshot; add a password manager to the excluded apps to keep its windows out.

**How do I browse and delete screenshots?** Drag the playhead along the day's track or use the arrow keys. Pinch, or press ⌘= and ⌘-, to zoom the track; ⌘0 shows the whole day. Drag a shot out to use it as a file. The Delete menu removes this screenshot, this session or this day, and Clear Screenshots... on the sidebar row's context menu removes everything.

**Can I search by part of a screenshot?** Yes. Drag over the part on the timeline and choose Find Similar from the menu that opens. The same menu transcribes, copies, shares or opens that part as a picture. Drag its edges to change it, or drag from inside it to take it out as a file. With nothing selected, right-click acts on the whole shot, and Option-drag takes the whole shot out.

**How much disk do screenshots use?** Shots are stored as video and nothing else, so a shot where little changed costs a few kilobytes. Settings > Capture > Screenshots shows the space in use and how long shots are kept: 7, 30 (the default) or 90 days, or forever.

**Can agents use my screenshots?** Yes, when Serving is on. A screenshot result says when it was taken and which apps were in use around then, and search accepts a time range with no query to list the files changed in that stretch. An agent can ask for the picture itself as a JPEG. A search from a linked Mac finds them too.

### Clipboard history

**What does Clipboard do?** When you turn it on, text and images you copy are kept as files and indexed, so you can search for something you copied last week. Click Clipboard in the sidebar to turn it on and to browse it. Items are kept for 30 days by default. What a password manager marks as secret is skipped, and agents see none of it. A linked Mac shows it only when you turn on Allow Clipboard History for that Mac.

### Settings, model, and privacy

**How is Settings organized?** Eight tabs: General, Files, Capture, Models, Performance, Storage, Linked Macs, and Serving.

**Which languages is Omni in?** English, Simplified Chinese, Traditional Chinese, Japanese, Korean, German, French and Spanish. Omni follows your Mac's language; to choose another, use the menu on the welcome screen or Settings > General > Language. Search is not tied to it: you can ask in any language and find files written in any other.

**How do I trade indexing speed for detail?** Settings > Performance: Max image size (1024-2048 px, default 1568), Max frames per video (6, 16, or 32, default 32), and Characters per chunk (1200-3600, default 1800).

**What does Indexing headroom do?** The memory indexing may use on top of what the model and the index need: from none up to 3 GB, 1 GB by default (1.5 GB with v5.1-omni-small). With less, indexing works in smaller batches and takes longer; none still works. It is in Settings > Performance under Memory, below what Omni is using now.

**Which embedding models are available?** v5.1-omni-nano, the default, and v5.1-omni-small, which finds more and indexes more slowly. Choose on first launch or in Settings > Models; switching between the two rebuilds the index. If you have v5, the same place offers the upgrade to v5.1, which indexes only pictures, videos and recordings again.

**Can I move the index?** Yes. Settings > Storage > Location > Change... copies the index to another folder, such as an external drive, and leaves the old copy for you to delete.

**Does anything leave my Mac?** Not from indexing, search, tagging or OCR: they run on the Mac. The network is used to download models, to check for a new version once a day, and to talk to Macs you link, directly and encrypted. Benchmark timings are sent only if you turn on Share results. With the network off, everything but those keeps working.

**What does Use the Neural Engine (ANE) do?** It moves embedding to the Neural Engine and the index scan to the CPU, so Omni leaves the GPU to other apps. Turn it on in Settings > Models. The first time, each kind of file moves over as its program is prepared.

**Where is the benchmark?** In developer mode: click the logo in Omni > About Omni five times, then open Settings > Performance. It generates the same data on every Mac (text, images, audio, video and a 946,568-row index) and reports indexing speed, query latency, search during bulk changes, memory, and the GPU against the Neural Engine (ANE). In Terminal it is omni benchmark, and omni benchmark --share sends that one report. Your files and index are not touched, indexing pauses during the run, and results are shared only if Share results is on.

**How are updates delivered?** Omni checks once a day on launch and prompts when a newer version exists. Omni > Check for Updates... checks now.

### Agents and API

**What does Serving do?** It runs a local HTTP server (default port 51234) with /v1/search, embedding endpoints, OCR endpoints, source management under /v1/sources, and an MCP endpoint at /mcp. Turn it on in Settings > Serving or with the toolbar's network button.

**How do I connect Claude Code or another MCP client?** Claude Code needs nothing turned on: claude mcp add --scope user omni -- /Applications/Omni.app/Contents/Helpers/omni mcp. Claude Desktop installs Omni from the .mcpb file of the latest release, and needs no server either. For a client that connects over HTTP, turn on Serve Omni over HTTP in Settings > Serving, then click MCP there for a ready-made config.

**Which MCP tools are available?** Twelve: search, search_inline, read_file, file_status, tag_image, ocr, decide (while the decision model is installed), get_linked_file, list_sources, add_source, pause_source, and remove_source. They return paths, scores, the passage that matched, tags, and transcripts; read_file returns a document's text by page, line, or offset, including Word, Pages, Keynote, PowerPoint, Excel, and Numbers files, a slide or a sheet at a time, and an image as a JPEG.

**What does the decide tool do?** It asks jina-decision-v1 about a text or JSON and returns a probability for every answer: yes or no, one of your options, or a level on a scale. Agents use it to check a command before running it, screen a page for injected instructions, or rank a list by a question. The model is an optional 16.1 GB download for Macs with 32 GB of memory or more, and it is also served at /v1/decisions.

**What is the SKILL.md button for?** It shows a skill file for agents that follow written instructions, generated from Omni's own tool definitions so it always matches the app. It tells the agent to use the omni command line, which works whether or not the server is on. Save it where your agent reads skills, such as ~/.claude/skills/search-mac-files/SKILL.md, or print it with omni skill.

**Can I use Omni from Shortcuts, Siri, or Spotlight?** Yes. Shortcuts has Search Files by Meaning, which returns files with the passage that matched without opening Omni, plus Search in Omni and Find Similar in Omni, which open the window. Make Find Similar a Quick Action to get it in Finder's context menu. Services > Search in Omni searches for text selected in any app.

**Is there a command line?** Yes. omni search "invoice from february" searches through the running app, starting it if needed, so no model is loaded twice. omni tools lists the tools, omni <tool> --help shows their options, and --json gives raw output. It ships inside Omni.app; Settings > Serving > Install... puts it on your PATH. It talks to the app over a private socket, so Serving does not need to be on.

**Which embedding APIs are supported?** OpenAI and Jina (/v1/embeddings), Cohere (/v1/embed, /v2/embed), and Gemini (:embedContent, :batchEmbedContents). Each honors its query or document role, such as input_type or taskType; a missing role means document.

**Can I run OCR over the API?** Yes. /v1/chat/completions takes the OpenAI chat shape with streaming, /v1/ocr takes Mistral's OCR shape with page selection, and MCP has an ocr tool (10 pages per call). Documents are sent as data: URIs or local paths; remote URLs are not fetched.

**Is the server safe to expose?** By default it listens on this Mac only. Local network access always requires a bearer token, generated if none is set. Path arguments are limited to indexed folders.
