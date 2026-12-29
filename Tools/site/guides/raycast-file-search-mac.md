title: Raycast file search: how to find files by what is in them
h1: Raycast file search, by content
description: Raycast finds files by name unless you turn on Content Search, which uses Spotlight’s index. How to turn it on, why it can be grayed out, and what to use for scans, photos and recordings.
short: Turn on Content Search, and what to use when you only remember the meaning.
date: 2026-12-28

Raycast matches file names. That is its default, and it is the reason a phrase you know is in a document finds nothing. It can look inside files too, once you ask it to.

## Turn on Content Search {steps}

1. Open Raycast’s Settings > File Search.
2. Turn on Content Search.
3. If it is grayed out, open System Settings > Spotlight and take your folders off the list of excluded ones.
4. Give Spotlight time to index them, then try the switch again.

Content Search asks Spotlight’s index, so it finds what Spotlight has read. If Spotlight itself misses the file, start with [why Spotlight cannot find a file](https://hanxiao.io/omni/guides/spotlight-cannot-find-file/).

## If a file is still missing

- Raycast skips hidden files, and whatever `.gitignore`, `.ignore` or `.rayignore` names. Use Ignore Files, in the same settings, turns that off.
- It indexes your home folder and Applications. An external drive has to be added under Search Scopes.
- Settings > File Search also lists the folders it excluded by itself because an app keeps rewriting them.

These come from [Raycast’s manual](https://manual.raycast.com/file-search), read on December 28, 2026.

## When you do not remember the words

Content Search needs a word that is in the file. “The contract that lets us leave early” is not in the contract, many photos hold no words at all, and what was said in a recording is not written down. That takes a search by meaning.

| You remember | Use |
| --- | --- |
| The file’s name | Raycast |
| A word in the text | Raycast with Content Search, or Spotlight |
| What it says, in any language | Omni |
| What a photo or a video shows | Omni |
| What was said or heard in a recording | Omni |

[Omni](https://hanxiao.io/omni/) is a free app beside Raycast, not a launcher. It reads the folders you choose with a model on your Mac, and opens a result at its page, line or time. Install it with `brew install omni`. I wrote it, so here is [how it compares with six other apps](https://hanxiao.io/omni/guides/spotlight-alternatives-mac/).

Raycast’s store has extensions for other engines that search by meaning. There is none for Omni.
