"""What each film is called and said to be: on YouTube, on hanxiao.io/omni/films and in the README. publish.py makes the files from it.
Every number is one the film says, the paper or docs/notes states."""
SITE = "https://hanxiao.io/omni/"
PLAYLIST = {"title": "Omni for Mac: Search Your Files by Meaning",
 "description": """Ten short films about Omni, a free and open source Mac app that finds files by what is in them: photos, PDFs, scans, recordings, videos, code and your own screen. Search, indexing and OCR run on the Mac.

Each film shows one feature in the real app and explains the design behind it: a one-bit index instead of a vector database, indexing that keeps up with every edit, search inside video and sound, scans into Markdown, a map of a folder, screen history, search for AI agents over MCP, linked Macs, and the Apple Neural Engine.

Download: https://hanxiao.io/omni
Source: https://github.com/hanxiao/omni-macos
Paper: https://arxiv.org/abs/2608.05543"""}
PAPER = "omni-macos: On-Device Omni-Modal Search on Apple Silicon. NeurIPS 2026 Workshop on On-Device Intelligence. https://arxiv.org/abs/2608.05543"
COMMON = ["Omni", "omni-macos", "semantic search", "Mac app", "macOS", "Apple Silicon", "on-device AI", "local AI", "open source", "MLX"]
# key: slug, YouTube title, heading on the site, its line, description for search engines, the text, chapters (line of the script, name), a guide, tags
FILMS = {
"01-teaser": dict(slug="search-your-mac-by-meaning", title="Omni: Search Your Mac by Meaning (Photos, PDFs, Audio, Video)", h="Search your Mac by meaning", line="A photo, a page, a voice and a scene, each found by describing it.",
 description="Omni is a free, open source Mac app that finds photos, PDF pages, voice memos and video scenes by describing them. One model on the Mac reads them all.",
 text=["You remember what was in the file, not what it was called. Omni is a free, open source Mac app that finds files by what is in them: a photo you can only describe, the page that answers a question, something said in a voice memo, a scene in the middle of a film.",
  "One embedding model reads words, pictures, sound and video into the same space, so one question ranks everything in one list. It runs on the Mac, on the GPU or the Neural Engine, and your files stay where they are. AI agents such as Claude Code and Codex can use the same search."],
 chapters=[("remember", "Find a photo by describing it"), ("page", "A page, a voice, a scene"), ("model", "One model for all of it"), ("local", "On your Mac, and for your agents")], guide="spotlight-cannot-find-file",
 tags=["search Mac by meaning", "Spotlight alternative", "find files on Mac", "photo search", "PDF search", "AI file search", "multimodal embeddings", "jina embeddings"]),
"02-video": dict(slug="search-inside-videos-and-recordings", title="Search Inside Videos and Recordings on Your Mac", h="Search inside videos and recordings", line="Describe a scene or a sentence, and open the film where it happens.",
 description="Find a scene in a video or something said in a voice memo by describing it. How Omni indexes film and sound on a Mac, without making a transcript.",
 text=["Describe a scene, and Omni opens the film at that part. Ask for something that was only ever said, and it finds the voice memo.",
  "Omni cuts a video into parts of up to four minutes and looks at frames spread across each. The soundtrack is cut by the minute and read as sound, without a transcript. Words, frames and sound land in one space with your question, and the closest part wins. Against a question, a good picture scores lower than a good paragraph, so Omni puts every kind of file on one scale before it ranks them."],
 chapters=[("hook", "A mole on the Moon, at 4:00"), ("said", "Something only said out loud"), ("cut", "How a film is indexed"), ("scale", "One scale for every kind")], guide="search-inside-videos-mac",
 tags=["search inside video", "find a scene in a video", "voice memo search", "audio search", "video search Mac", "multimodal retrieval", "video embeddings"]),
"03-onebit": dict(slug="no-vector-database", title="No Vector Database: Searching a Million Passages With 1 Bit per Dimension", h="No vector database", line="Every passage read for every question, at one bit a number.",
 description="How Omni searches almost a million passages in 9 ms on an M4 Pro without a vector database: rotate the embeddings, keep one bit per dimension, scan them all.",
 text=["Most semantic search runs on a vector database. A database builds a graph so that it can skip most of your files, but files change all day, and the graph has to be repaired every time. Omni has no graph.",
  "It keeps a second, tiny copy of the index. Each embedding is rotated, so that every number carries its share, and only the signs are kept: one bit a dimension, a sixteenth of the size. A question is compared with every passage by counting bits on the GPU, and the best few are scored again with the exact numbers. On an M4 Pro, a question over 946,568 passages takes 9.2 ms at the median, and that includes embedding the question."],
 chapters=[("hook", "Why no vector database"), ("copy", "Rotate, then keep the signs"), ("scan", "Reading every passage"), ("speed", "9 ms over a million passages")], guide=None,
 tags=["vector database", "binary quantization", "1-bit quantization", "HNSW alternative", "approximate nearest neighbor", "embedding search", "Metal GPU", "Hamming distance", "RAG"]),
"04-current": dict(slug="an-index-that-keeps-up", title="Semantic Search That Keeps Up With Every Edit", h="An index that keeps up", line="Save a file and search for the sentence you just wrote.",
 description="Change a sentence and save: Omni reads one passage again. Content-defined chunking, content hashes and indexing that yields to your search, explained.",
 text=["You change one sentence and save. How much of the document has to be read again? In Omni, one passage.",
  "A rolling hash over the text decides where it is cut, so an edit moves only the cuts beside it. Each passage is named by its content, and content that Omni has seen before, in this file or any other, is not embedded again. While you type, indexing hands the GPU a few layers of the model at a time, and your search goes in between. On an M4 Pro, indexing a saved edit takes 15 ms at the median, on an index of 946,568 passages."],
 chapters=[("hook", "One sentence changed"), ("cut", "Cut and named by content"), ("yield", "Indexing steps aside, 15 ms a save")], guide=None,
 tags=["content-defined chunking", "gear hash", "incremental indexing", "deduplication", "RAG chunking", "real-time index", "embedding cache"]),
"05-ocr": dict(slug="scans-into-markdown", title="Turn Scanned PDFs Into Markdown on Your Mac, Offline", h="Scans into Markdown", line="Headings, tables and formulas, written out beside the page.",
 description="Turn a scanned PDF into Markdown on a Mac, offline: tables, formulas and headings beside the page. How speculative decoding makes the OCR model faster.",
 text=["A scan is a photograph of a page: no text, no table, nothing to copy. Open it in Omni, and the OCR model jina-ocr-v1 writes it out as Markdown, with headings, tables and formulas, beside the page.",
  "The model writes one small piece at a time, and every piece costs a full pass through the network. So a small helper guesses the next three, and the large model checks all three in one pass and keeps what is right. The text stays the large model's own, and it comes faster: forty pages take 44 s on an M3 Ultra. Finding a scan needs none of this, because every scanned page is indexed as a picture together with the words on it."],
 chapters=[("hook", "A scan has no text"), ("slow", "Three guesses, one check"), ("search", "Finding a scan, and checking a digit")], guide="search-scanned-pdfs-mac",
 tags=["OCR Mac", "scanned PDF to text", "PDF to Markdown", "offline OCR", "speculative decoding", "jina-ocr-v1", "table extraction", "document AI"]),
"06-map": dict(slug="a-folder-as-a-map", title="See a Folder as a Map: UMAP on Your Own Files", h="A folder as a map", line="Files about the same thing become a place, with a name.",
 description="See what is in a folder before you open it: Omni lays files out by meaning with UMAP and names each place in one word. How the map is made, on the Mac.",
 text=["The same folder, by what is in it. Files about the same thing lie together and rise as land, and the model names each place in a word.",
  "Omni has already given every file a place in the model's space of 768 dimensions. UMAP lays them out in two and keeps close files close. For a name, Omni takes the middle of a place, subtracts what all places have in common, and looks up the nearest of 25,465 words. Zoom in for the places inside a place, or click a file for the ten most like it. 66,281 files are laid out in 0.55 s on an M3 Ultra."],
 chapters=[("hook", "The same folder, by meaning"), ("flat", "From 768 dimensions to two"), ("name", "How a place gets its name"), ("near", "The ten nearest, and 66,281 files in 0.55 s")], guide="find-photos-by-description-mac",
 tags=["UMAP", "data visualization", "embedding visualization", "photo organizer Mac", "clustering", "dimensionality reduction", "MLX UMAP"]),
"07-screen": dict(slug="rewind-your-screen", title="Rewind Your Mac: Search Everything That Was on Your Screen", h="Rewind your screen", line="Describe what you saw on Tuesday and go back to it.",
 description="A private screen history for the Mac: Omni keeps your screen as video, on the Mac only, and finds a moment by what was on it. Off until you turn it on.",
 text=["It was on your screen on Tuesday, and you never saved it. With Screenshots turned on, Omni keeps a picture of your screen every five seconds while you work, and nothing when nothing has changed. Scrub back through the day, or describe what you saw.",
  "The pictures are stored as HEVC video, so only what changes takes up room: on a stretch of typing, a shot measured 5 KB instead of the 103 KB of a separate picture. The words on the screen are read in overlapping squares at full resolution, so small print is found too. It is off until you turn it on, you choose which apps are left out, a locked screen is never recorded, and shots are deleted after thirty days."],
 chapters=[("hook", "You never saved it"), ("scrub", "Scrub, or describe it"), ("read", "Small print, and a part of a shot"), ("yours", "Off until you turn it on")], guide="search-screenshots-mac",
 tags=["screen history Mac", "Rewind alternative", "Recall for Mac", "screenshot search", "private screen recording", "screen timeline", "local screen history"]),
"08-agents": dict(slug="search-for-your-agents", title="Give Claude Code and Codex a Search Engine for Your Mac (MCP)", h="Search for your agents", line="Claude Code, Codex and Cursor get the page and the passage.",
 description="Give Claude Code, Codex or Cursor local semantic search over your Mac: files, pages, photos and recordings through MCP, a command line or HTTP.",
 text=["Your agent can grep your code. It cannot grep a photo, a scan or a voice memo. Omni gives it one search over everything on your Mac.",
  "The agent asks in its own words and gets back a place: the file, the page and the passage that matched, so it reads one page instead of the whole document. In our test, Claude searched with Omni and answered 23 of 24 questions when it got the passage and the page, and 16 when it did not. Photos come back together on one numbered sheet. The search runs on your Mac; what the agent then reads goes to its model, so you choose the folders.",
  "MCP: claude mcp add --transport http omni http://127.0.0.1:51234/mcp",
  "Command line: omni search 'boats at sunset' --kinds image"],
 chapters=[("hook", "What grep cannot find"), ("ask", "A question, a page, an answer"), ("sheet", "Twenty photos on one sheet"), ("honest", "What leaves your Mac")], guide="search-mac-files-from-claude-codex-cursor",
 tags=["MCP server", "Claude Code", "Codex", "Cursor", "Model Context Protocol", "AI agents", "local RAG", "agent tools", "search files with Claude"]),
"09-linked": dict(slug="linked-macs", title="Linked Macs: One Search Across All Your Macs", h="One search, every Mac", line="Six digits link two Macs. Each keeps its own index.",
 description="Search all your Macs at once: link them with six digits, and each searches its own index. TLS 1.3, no server in between, and what the six digits prove.",
 text=["The file you need is on your other Mac. Link the two with six digits, and one search asks both. Each Mac searches its own index on its own chip; only the question and the answers travel, and a file stays where it is until you open it.",
  "The digits prove that nobody is sitting between the two Macs. After that, each knows the other by its key, over TLS 1.3. With no network in common, two Macs near each other talk directly over Wi-Fi, and a third Mac of yours can carry the connection without being able to read it. Omni times every way there is and takes the fastest. If a Mac is asleep, your search goes on without it."],
 chapters=[("hook", "Two Macs, one search"), ("proof", "What the six digits prove"), ("relay", "Direct Wi-Fi, or through a third Mac")], guide="search-files-on-another-mac",
 tags=["search multiple Macs", "federated search", "peer to peer", "TLS 1.3", "remote file search", "Mac Studio", "MacBook Pro", "home network"]),
"10-ane": dict(slug="search-on-the-neural-engine", title="Semantic Search on the Apple Neural Engine: Under Half the Energy", h="On the Neural Engine", line="Under half the energy, and a free GPU.",
 description="Omni moves its embedding model to the Apple Neural Engine: indexing text takes 20 to 45% of the energy it takes on the GPU. Fixed shapes, 16 bits, and the results.",
 text=["Reading your files takes work. One switch moves it from the GPU to the Neural Engine, and the GPU is free for everything else. While Omni 0.25.2 indexes text on an M3 Ultra, the whole Mac then draws 39 W above idle instead of 180: half the speed (41,936 tokens a second instead of 80,646) for 41% of the energy (0.93 kJ per million tokens instead of 2.26). An M4 is faster on its Neural Engine (23,406 tokens a second instead of 12,830) and uses a fifth of the energy (0.46 kJ instead of 2.32). The film's 134 W and 21 W are from an earlier run that counted only the chip.",
  "The Neural Engine only runs programs of a fixed shape, so Omni builds one for every length of text, and they share one set of weights. It counts with sixteen bits, where a large number overflows, so each row is scaled down before it is squared. Search moves to the CPU: on an M4, a question asked while Omni is indexing is answered in 16 ms instead of 45. On an M3 Ultra it takes 12 ms instead of 11; the film's 5.8 and 65.9 are from the earlier run. On our labeled test the results are as good: an MRR of 0.905 against 0.896."],
 chapters=[("hook", "134 watts, and 21"), ("what", "What the Neural Engine is"), ("shape", "One program for every length"), ("sixteen", "Sixteen bits, and search on the CPU")], guide=None,
 tags=["Apple Neural Engine", "ANE", "Core ML", "M3 Ultra", "energy efficiency", "transformer on Neural Engine", "fp16 overflow", "embedding model"]),
}
