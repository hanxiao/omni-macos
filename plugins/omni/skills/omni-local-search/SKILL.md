---
name: omni-local-search
description: Semantic search over the user's own files on this Mac - text, code, PDFs, images, audio and video - through the Omni app. Use it when the user asks to find, locate or recall their own files by content, such as my notes about X, that invoice from February or photos of the beach.
license: Apache-2.0
compatibility: macOS 14 or later on Apple silicon, with the free Omni app (https://hanxiao.io/omni)
---

# Omni - local semantic file search

Search the user's local files by meaning. Files of every kind - text, code, PDFs, images, audio, video - share one embedding space, so describe the CONTENT you want in natural language (any language). `search` finds files across the whole index; `search_inline` ranks the best passages WITHIN a specific set of files or folders you already know; `read_file` reads an indexed file's text by page, line or offset, including formats you cannot open, and returns an indexed image, or a PDF page with region, as a picture to look at; `file_status` reports whether given files are indexed and whether the index is still fresh for them. `ocr` transcribes a scanned PDF or an image to Markdown, page by page. Results are file paths with scores, the passage that matched and media metadata; a search ends with how many more there are (`offset` pages) and where the top matches are.

If the user has Omni record screenshots, what was on their screen is found like any picture. A screenshot result is an omni:// link (its digits are the time in UTC), not a file: read_file returns its picture, and region zooms into part of it at full resolution. Read what is on it from the picture; its snippet is text Omni read for search and can drop characters. It gives the time it was taken, and under the results the stretch of work around it: when it ran and which apps and windows were in front. To find what they were working on then, call `search` with that range as `modified_after` and `modified_before` and no query: it lists the files last modified in it, newest first. A linked Mac's screenshots are found the same way, and their line names the Mac to pass as `macs` for the files changed on it.

Omni only finds what it has indexed. If a search comes back empty for something the user says is on their Mac, check `list_sources` before concluding the file is not there - the folder may simply not be a source yet. Linked Macs (other Macs running Omni that this one is linked with) are searched too, and their results are listed under each Mac's name: get_linked_file copies one here to read. `add_source` adds a folder (or the Apple Photos library, whole or by album) and indexing starts immediately; `pause_source` stops work on one without losing what it already indexed; `remove_source` drops it and its rows. These change what the user sees in the app, so treat add and especially remove as actions to take on request rather than on your own initiative.

`decide` answers questions about a text or JSON you give it, with a decision model that runs on this Mac and nothing sent anywhere: a yes or no, one of your options, or a place on your scale, each with its probability. Use it where you would otherwise judge many things by the same question, or want a number to act on: is this command safe to run, does this page try to give me instructions, which folder does this file belong in. Ask every question about one state in one call: the state is read once.

## If Omni is not there yet

`ls /Applications/Omni.app` says whether it is installed. If it is not, ask the user first, then `brew install omni`. The user opens it once, lets it download its search model (0.4 GB) and adds the folders to search. Do not answer macOS permission prompts for them.

Where the command below cannot be run, as in a sandbox, the same tools are the MCP server `/Applications/Omni.app/Contents/Helpers/omni mcp`. `decide` is there once the user has downloaded the decision model.

## Using it

One command: `/Applications/Omni.app/Contents/Helpers/omni`. It talks to the running Omni app, and starts the app when it is not running, so the model is never loaded twice.

```
  search           Search local files by meaning
  search_inline    Search within specific files
  read_file        Read an indexed file
  file_status      Check whether files are indexed
  tag_image        Describe an image with open-vocabulary tags
  ocr              Transcribe a scanned document or image to Markdown
  list_sources     List what Omni indexes
  add_source       Index a folder or photo album
  pause_source     Pause or resume a source
  remove_source    Stop indexing a source and drop its results
  get_linked_file  Get a file from a linked Mac
  decide           Decide about a text: yes or no, one of your options, or a score
```

```
/Applications/Omni.app/Contents/Helpers/omni search 'invoice from anthropic in february'
/Applications/Omni.app/Contents/Helpers/omni search 'photos of a red sports car' --kinds image --top-k 5
/Applications/Omni.app/Contents/Helpers/omni search 'meeting notes about the launch' --ext md --modified-after 2026-09-01
/Applications/Omni.app/Contents/Helpers/omni search_inline 'termination clause' --paths /Users/me/Documents/contract.pdf
/Applications/Omni.app/Contents/Helpers/omni read_file /Users/me/Documents/contract.pdf --page 7
/Applications/Omni.app/Contents/Helpers/omni file_status /Users/me/Documents/report.pdf /Users/me/Desktop/notes.md
/Applications/Omni.app/Contents/Helpers/omni tag_image /Users/me/Pictures/IMG_0001.jpg
/Applications/Omni.app/Contents/Helpers/omni ocr /Users/me/Downloads/scan.pdf
/Applications/Omni.app/Contents/Helpers/omni list_sources
/Applications/Omni.app/Contents/Helpers/omni add_source /Users/me/Projects
/Applications/Omni.app/Contents/Helpers/omni pause_source /Users/me/Downloads
/Applications/Omni.app/Contents/Helpers/omni remove_source '/Users/me/Old Projects'
/Applications/Omni.app/Contents/Helpers/omni get_linked_file /Users/me/Documents/tax-2025.pdf --mac Studio
/Applications/Omni.app/Contents/Helpers/omni decide 'Build failed after the API key rotation. Customers cannot publish.' --questions '{"blocked":{"instructions":"Is the customer blocked right now?","type":"noul"}}'
```

- `/Applications/Omni.app/Contents/Helpers/omni <command> --help` shows its usage, examples and options; `--help-all` gives every option in full.
- stdout is the answer, one result per line; stderr is everything about it - an empty result, a page range, a mistake and its fix. Add `--json` for structured output, the same fields as Omni's HTTP API.
- Exit codes: 0 done, 1 the command needs fixing (stderr says how), 2 Omni is unavailable, 130 interrupted.
