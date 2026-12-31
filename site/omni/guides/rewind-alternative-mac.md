# After Rewind: search your screen history

Rewind recorded what was on your screen and let you search it. Its company was bought by Meta, and [an update on December 19, 2025 turned the recording off](https://9to5mac.com/2025/12/05/rewind-limitless-meta-acquisition/). Two apps whose source you can read do that job on a Mac today.

## Omni or Screenpipe

| | Omni | Screenpipe |
| --- | --- | --- |
| Records the screen | Yes | Yes |
| Records sound and meetings | No | Yes, with transcripts |
| Finds a moment by | The words on it, or what it looks like | The words on it, or what was said |
| Also searches your files | Yes | No |
| Full history | Free | $25 a month |
| Source | Open, Apache 2.0 | Readable; commercial use needs a licence |
| Runs on | Mac | Mac, Windows, Linux |

Screenpipe’s side is from its [pricing page](https://screenpipe.com/pricing) and [repository](https://github.com/screenpipe/screenpipe) on December 28, 2026; “No” means they do not mention it. Its free plan searches recent activity. [Fenn](https://usefenn.com/), which is closed source, lists a screen memory too.

If you need what was said in a call, take Screenpipe. Omni never listens. If you want last Tuesday’s chart, or the page you had open before lunch, both will do, and Omni finds it together with your files.

## Turn it on in Omni

1. Install Omni with `brew install omni` and open it.
2. Click Screenshots in the sidebar and turn it on. macOS asks for permission to record the screen.
3. Under Settings > Capture > Screenshots, leave out the apps nobody should see again, a password manager first.
4. Later, describe what you saw: “bar chart with one red bar”, “flight to Lisbon”. Or drag the playhead through the day.

![One day on the timeline. The dots are the stretches the Mac was in use, and the playhead stands on 10:17.](https://hanxiao.io/omni/assets/clips/timeline-light.webp)

## What it keeps

It takes a picture every five seconds while you type, click or scroll, and none when nothing changed or the screen is locked. The pictures stay on the Mac for 30 days, unless you choose 7, 90 or forever. With a 4K display in daily use a month settles at several gigabytes.

An agent you connect can search them too, so think about what is on your screen before you do that. More about [finding old screenshots](https://hanxiao.io/omni/guides/search-screenshots-mac/).

## Your old Rewind recordings

Omni does not read them. If you exported pictures or text, put those in a folder and add the folder.

Last changed 2026-12-30. https://hanxiao.io/omni/guides/rewind-alternative-mac/
