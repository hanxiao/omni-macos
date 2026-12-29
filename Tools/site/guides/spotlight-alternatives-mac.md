title: Spotlight alternatives for Mac, by what you want to find
h1: Spotlight alternatives for Mac
description: Raycast, HoudahSpot, DigUp, Fenn, Dhito, BeaconFind and Omni compared: which ones search Spotlight’s own index, which ones search by meaning, and what each costs.
short: Which apps search Spotlight’s index, and which search by meaning.
date: 2026-12-28

There are two kinds. Some give you a better window onto the index Spotlight already keeps. Others read your files again and search by meaning, so they also find photos, scenes and scans that have no words to match. Which one helps depends on why Spotlight failed you.

## If Spotlight finds it, but slowly or among too much

These use the same index as Spotlight. They find what it can find, and nothing it cannot.

| App | What it adds | Price |
| --- | --- | --- |
| [Raycast](https://manual.raycast.com/file-search) | A launcher with file search. By name; inside files through Spotlight’s index, once you turn Content Search on | Free, with paid plans |
| [HoudahSpot 7](https://www.houdah.com/houdahSpot/) | Criteria you combine and exclude, hundreds of columns, text previews. It has no OCR of its own | $39 once |

## If the words you remember are not in the file

These keep an index of their own, on the Mac, and compare meaning. On a Mac, all of them need Apple silicon.

| App | Finds | Price | Source |
| --- | --- | --- | --- |
| [Omni](https://hanxiao.io/omni/) | Documents, code, scans, photos, audio, video, screen history | Free | Open, Apache 2.0 |
| [DigUp](https://github.com/ARahim3/DigUp) | Documents, code, scans, photos, audio, video. Also on Windows and Linux, in beta | Free | Open, MIT |
| [Fenn](https://usefenn.com/spotlight-alternative) | Documents, scans, photos, audio and video with transcripts, faces | $9 a month billed yearly, or $249 | Closed |
| [Dhito](https://dhito.io/pricing) | Documents, photos, audio and video with transcripts, Apple Notes | $4.99 a month, or $99 | Closed |
| [BeaconFind](https://beaconfind.app/) | Documents, scans, photos, faces, audio and video with transcripts. Also on Windows | $2 a month, or $29 | Closed |

Prices and features are from each app’s own page on December 28, 2026.

## Which one to use

- **You know the name.** Stay with Spotlight, or Raycast if you want a launcher too.
- **You know the exact words, and there are many files.** HoudahSpot.
- **You need every sentence of a recording as text, or people by their face.** Fenn or BeaconFind. Omni finds the minute, but keeps no transcript and does not know who is who.
- **You also work on Windows.** BeaconFind or DigUp.
- **You want Claude, Codex or a script to search too.** Omni. It has a command line and an [MCP server](https://hanxiao.io/omni/guides/mcp-server-local-files-mac/) over the same index.

## Try search by meaning, with Omni {steps}

1. Install it with `brew install omni`, or from [hanxiao.io/omni](https://hanxiao.io/omni/).
2. Open it, let it download its model (0.4 GB) and add the folders to search.
3. Press ⌘F and describe the file, in any language. The result names the page, line, slide, cells or time.

![boats](“rowing boats on a lake” finds photos called IMG_2047 and IMG_2052, and two paintings.)

## What it costs you

A search by meaning is a second index beside Spotlight’s. The first pass takes a while, and the app has to run to keep up with your files. Omni is written by the author of this page. Its code is free for any use; its models are licensed for [non-commercial use](https://hanxiao.io/omni/help/#can-i-use-omni-at-work).

If Spotlight should have found the file and did not, [repair it first](https://hanxiao.io/omni/guides/spotlight-cannot-find-file/).
