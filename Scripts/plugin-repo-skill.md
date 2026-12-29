---
name: search-mac-files
description: Semantic search over the user's own files on this Mac - text, code, PDFs, images, audio and video - through the Omni app. Use it when the user asks to find, locate or recall their own files by content, such as my notes about X, that invoice from February or photos of the beach.
license: Apache-2.0
compatibility: macOS 14 or later on Apple silicon, with the free Omni app (https://hanxiao.io/omni)
---

# Omni - search the files on this Mac by meaning

Files of every kind - text, code, PDFs, images, audio, video - are searched by what is in them, so describe the content you want in natural language, in any language. Results are file paths with scores, the passage that matched and its page, line or time.

This skill only searches and reads. It needs the Omni app, which the user installs and sets up. If `/Applications/Omni.app` is not there, stop and say that this needs the free app from https://hanxiao.io/omni. Do not install it.

## Commands

Everything is one program, `/Applications/Omni.app/Contents/Helpers/omni`. It asks the Omni app, and opens it when it is closed. Use only these commands of it:

```
  search           Search local files by meaning
  search_inline    Rank the best passages within files or folders you name
  read_file        Read an indexed file's text by page, line or offset, or see an indexed image
  file_status      Check whether files are indexed
  list_sources     List the folders Omni indexes
  tag_image        Describe an image with short tags
  ocr              Read a scanned PDF or an image as Markdown
```

```
/Applications/Omni.app/Contents/Helpers/omni search 'invoice from anthropic in february' --macs none
/Applications/Omni.app/Contents/Helpers/omni search 'photos of a red sports car' --kinds image --top-k 5 --macs none
/Applications/Omni.app/Contents/Helpers/omni search 'meeting notes about the launch' --ext md --modified-after 2026-09-01 --macs none
/Applications/Omni.app/Contents/Helpers/omni search_inline 'termination clause' --paths /Users/me/Documents/contract.pdf
/Applications/Omni.app/Contents/Helpers/omni read_file /Users/me/Documents/contract.pdf --page 7
/Applications/Omni.app/Contents/Helpers/omni file_status /Users/me/Documents/report.pdf /Users/me/Desktop/notes.md
/Applications/Omni.app/Contents/Helpers/omni list_sources
/Applications/Omni.app/Contents/Helpers/omni tag_image /Users/me/Pictures/IMG_0001.jpg
/Applications/Omni.app/Contents/Helpers/omni ocr /Users/me/Downloads/scan.pdf
```

- Give every `search` the option `--macs none`. It keeps the search on this Mac.
- `<command> --help` shows a command's options.
- stdout is the answer, one result per line; stderr is everything about it, such as an empty result, a page range, or a mistake and its fix. `--json` gives structured output.
- Exit codes: 0 done, 1 the command needs fixing (stderr says how), 2 Omni is unavailable, 130 interrupted.

## What it can find

Omni finds only what it has indexed. If a search comes back empty for something the user says is on their Mac, `list_sources` shows whether its folder is indexed. If it is not, tell the user: folders are added and removed in Omni, by them.

A result that is an `omni://` link is a screenshot the user had Omni take, not a file. `read_file` returns its picture.
