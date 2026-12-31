title: Find an old screenshot on a Mac by what was on it
h1: Find an old screenshot
description: A desktop full of files called Screenshot 2026-11-03 at 14.02.11. How to find one by the words or the picture on it, and how to go back to what was on your screen last week.
short: Screenshots by their words or picture, and your screen last week.
date: 2026-12-26

Every screenshot is called after the second it was taken. What you remember is what was on it: an error message, a chart, somebody’s address.

## What macOS does

Spotlight and Photos can [search by the text inside images](https://www.apple.com/newsroom/2022/10/macos-ventura-is-now-available/), so a screenshot with a rare word on it often turns up when you type that word. Photos also lists the screenshots of your library by media type.

It needs the exact word. A screenshot of a chart, a map or a design has few.

## Search the ones you have, with Omni {steps}

1. Install it with `brew install omni` and add the folder your screenshots land in, usually Desktop.
2. Search for the words or for the picture: “certificate expired error”, “bar chart with one red bar”. Omni reads the text on every screenshot and also looks at it as a picture.
3. Add `after:2w` or `in:Desktop` if there are too many.
4. To take the text out, right-click and choose Transcribe.

## Go back to a screen you never saved

Omni can also keep a record of your screen. It is off until you turn it on: click Screenshots in the sidebar.

![timeline](One day on the timeline. The dots are the stretches the Mac was in use, and the playhead stands on 10:17.)

It takes a picture every five seconds while you type, click or scroll, and stores nothing when the screen has not changed. You can scrub through the day, or search it like any other picture. Drag over a part of a shot to search by that part, copy it or transcribe it.

It all stays on the Mac and is kept for 30 days, unless you choose 7, 90 or forever. If you come from the Rewind app, here is [how the two compare](https://hanxiao.io/omni/guides/rewind-alternative-mac/). Leave apps out under Settings > Capture > Screenshots; a password manager is the first to add. Nothing is recorded while the screen is locked.

## How much room it takes

Shots are stored as video, so one where little changed is a few kilobytes. It depends on the display far more than on the hours: with a 4K display in daily use a month settles at several gigabytes. The same settings page shows the space in use.

## What it gets wrong

- Small text is read well enough to find the shot, but letters can be dropped. Read the picture, not the excerpt.
- If you type only a code, such as an order number, the files that contain it come first. In a sentence it is searched by meaning.
