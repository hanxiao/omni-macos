title: Spotlight can’t find a file? How to fix it, or search by meaning
h1: When Spotlight can’t find a file
description: Spotlight looks for names and words. How to repair it when it misses a file it should find, and how to search a Mac by meaning when you do not remember the words.
short: How to repair Spotlight, and what to use when you forgot the words.
date: 2026-12-26

There are two reasons. Either Spotlight should have found the file and did not, which can be repaired, or the words you remember are not in the file, and no repair will help.

## If you know the name or a word in it

Spotlight should find it. Apple’s [page on unexpected results](https://support.apple.com/en-us/102321) comes down to this:

1. Look at the top of the Spotlight window for a progress bar. After an update or a large copy, indexing can take hours or even days.
2. In System Settings > Spotlight (or Siri & Spotlight), make sure the kind of file is turned on.
3. Rebuild the index of the folder: click Search Privacy (or Spotlight Privacy) at the bottom, add the folder or disk, wait a few seconds, remove it again and click Done.

## If you only know what it was about

A note about “cancelling the lease early” may say “termination by the tenant”. A photo has no words in it at all. For these there is search by meaning, which compares what you type with what is in the file.

| You remember | Spotlight | Omni |
| --- | --- | --- |
| The name, or a word in the text | Finds it at once | Finds it too |
| What a document is about | If you hit on a word that is in it | The page or the line |
| What is in a photo | Photos in your library, and text in images | Pictures in any folder |
| What was said in a recording | By its name and date | The minute it was said |
| A file in another language | In the words of that language | In any language |

Siri AI came with macOS 27 and can find photos, messages and files when you ask. It is a beta, needs a Mac with Apple Intelligence, and works in [ten languages](https://support.apple.com/guide/mac-help/siri-ai-take-action-in-apps-on-mac-g8vk8xe4xtmk/mac). If you have it, try it first.

## Search by meaning, with Omni {steps}

1. Install it with `brew install omni`, or from [hanxiao.io/omni](https://hanxiao.io/omni/). It is free and open source, and it runs on any Mac with Apple silicon and macOS 14 or later.
2. Open it once, let it download its model (0.4 GB), and add the folders to search.
3. Press ⌘F and describe the file. The language does not have to be the one the file is in.
4. Read the result: it names the page, line, slide, cells or time, and opens there.

![attention](“how does attention scale with sequence length” finds page 6 of a paper, and the other passages that answer it.)

## Which one to use

Use Spotlight to open apps, and for anything you know the name of. It is always there and needs nothing. Omni also matches file names, but it is a second index on your disk, it has to run to keep up with your files, and the first pass takes a while: an M4 reads about 13 text files a second.

A list ordered by meaning always has a next best match, so the last results are often about something else. Omni folds what scores low under “Show Weaker Matches”.

Other apps, free and paid, are in [Spotlight alternatives for Mac](https://hanxiao.io/omni/guides/spotlight-alternatives-mac/).
