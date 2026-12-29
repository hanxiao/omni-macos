title: Local AI file search on a Mac: five apps compared
h1: Local AI file search on a Mac
description: Omni, DigUp, Fenn, Dhito and BeaconFind search the files on a Mac by meaning without uploading them. What each one reads, costs and leaves out, checked in December 2026.
short: Five apps that search by meaning without uploading your files.
date: 2026-12-28

Semantic search used to mean sending your files to a server. On a Mac with Apple silicon a small model can now do it on the spot: it turns each passage, picture and stretch of sound into a list of numbers, and a search compares yours with all of them. Here are five apps that do.

## Side by side

| | Omni | DigUp | Fenn | Dhito | BeaconFind |
| --- | --- | --- | --- | --- | --- |
| Price | Free | Free | $9 a month, or $249 | $4.99 a month, or $99 | $2 a month, or $29 |
| Open source | Yes | Yes | No | No | No |
| Photos | Yes | Yes | Yes | Yes | Yes |
| Audio, video | By sound and picture | By sound and picture | Transcript | Transcript | Transcript |
| Scans | As pages, and to Markdown | As pages | Yes | Text in pictures | Yes |
| Chat | No | No | Yes | Yes | Yes |
| Agents | MCP, command line, HTTP | No | No | No | No |
| Several Macs | Yes | No | From iPhone | No | No |
| Runs on | macOS 14 | macOS 14, Windows, Linux | macOS 14 | macOS 13 | macOS 12, Windows |

From the pages of [Omni](https://hanxiao.io/omni/), [DigUp](https://github.com/ARahim3/DigUp), [Fenn](https://usefenn.com/), [Dhito](https://dhito.io/) and [BeaconFind](https://beaconfind.app/) on December 28, 2026. “No” means that page does not mention it, and a macOS version means that one or later. Fenn’s monthly price is billed for a year. On a Mac all five need Apple silicon.

## Transcripts, or sound itself

Fenn, Dhito and BeaconFind write down what is said and search the text. That gives you the sentence, and misses whatever is not speech. Omni and DigUp compare your words with the sound and the picture themselves, so a sound or a scene can match without anybody naming it, but there is no text to copy.

## Without a vector database

Most tutorials for local RAG begin with a vector database. On one Mac there is no need for it. Omni keeps one bit for each number of a vector, compares the question with every passage, and then ranks the best ones again at full precision. On an index of 946,568 passages a search takes 6 to 16 milliseconds, [depending on the Mac](https://hanxiao.io/omni/benchmarks/). How it works is in [a film of a minute](https://hanxiao.io/omni/films/no-vector-database/) and in [the paper](https://arxiv.org/abs/2608.05543).

## How to choose

- Ask questions and get an answer in sentences: Fenn, Dhito or BeaconFind have a chat. With Omni you connect the agent you already use.
- Exact quotes from recordings: one with transcripts.
- Free and open: Omni or DigUp.
- Give Claude Code, Codex or Cursor the same search: Omni, over [MCP or a command line](https://hanxiao.io/omni/guides/search-mac-files-from-claude-codex-cursor/).

I wrote Omni, so test this on your own files. Dhito and BeaconFind give you 14 days to try them.

## What none of them is good at

- A file name you know. Spotlight is faster and already there.
- “Nothing found”. A list ordered by meaning always has a next best match.
- Being finished at once. Reading ten thousand photos takes Omni 3 minutes on an M3 Ultra and 16 on an M4.
