# Find a photo by describing it

You remember what was in the picture, not what the file is called. Photos can search your library by description when Apple Intelligence is on. Omni does it for the pictures in any folder, and for the Photos library too.

![Eleven pictures for “rowing boats on a lake”. The first ones are called IMG_2047 and IMG_2052, and two of the others are paintings.](https://hanxiao.io/omni/assets/clips/boats-light.webp)

## What macOS does

In Photos, click the search field and type what is in the picture. Words like “beach” or “birthday cake” work on any Mac, and so does text that can be read in the photo. With Apple Intelligence you can type a whole description, and Photos also finds moments in videos. Apple says [how to search in Photos](https://support.apple.com/guide/photos/search-for-photos-and-videos-pht64de33e5a/mac), and that Apple Intelligence is not available in every language or region.

It searches your Photos library. The pictures in Downloads, in a project folder or on an external drive are not in it until you import them.

## With Omni

1. Install it with `brew install omni`, or from [hanxiao.io/omni](https://hanxiao.io/omni/). Open it once and let it download its search model, 0.4 GB.
2. Click Add... in the sidebar and choose the folders your pictures are in. The Photos library can be added as well, as a whole or by album.
3. Press ⌘F and describe the picture: “red bicycle against a wall”, “whiteboard with a diagram”. Any language works, and the results change as you type.
4. Narrow it down if there are too many: `type:image` leaves out other files, `in:Pictures` keeps to one folder, `after:2026-06` to the time since June.
5. Close, but not the one? Right-click it and choose Find similar. You can also drop a picture on the search field to search by it.

You can search while the first index is being made. Later only new and changed files are read.

## How long the first index takes

| Mac | Photos a second | 10,000 photos |
| --- | --- | --- |
| M3 Ultra, 512 GB | 65 | 3 minutes |
| M1 Ultra, 128 GB | 39 | 4 minutes |
| M4 Pro, 48 GB | 30 | 6 minutes |
| M3 Pro, 18 GB | 20 | 8 minutes |
| M1 Pro, 16 GB | 19 | 9 minutes |
| M4, 16 GB | 16 | 10 minutes |
| M2, 16 GB | 12 | 14 minutes |

The pictures are described on the Mac. None of them is uploaded, and it works with the network off.

## What it gets wrong

- The right picture is not always the first one. On our test folder, 239 files with 46 pictures among them, it came first for 10 of 13 descriptions in English, and for 5 of 10 in other languages. With the larger model, Small, it was all 13 and 8 of 10.
- It does not know who people are. Photos has albums for people and pets; Omni finds “two people on a bench”, not Maya.
- Photos that are only in iCloud are skipped. Settings > Storage says how many there are.
- For a picture of a document, search for the words on it.

Last changed 2026-12-26. https://hanxiao.io/omni/guides/find-photos-by-description-mac/
