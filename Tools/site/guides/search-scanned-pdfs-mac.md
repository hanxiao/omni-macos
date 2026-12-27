title: Search and transcribe scanned PDFs on a Mac, offline
h1: Search scanned PDFs
description: A scan is a picture of a page, so search finds nothing in it. How to make scanned PDFs searchable on a Mac, one with Preview or a whole folder with Omni, and how to turn them into Markdown.
short: Find a page in a folder of scans, and turn it into text.
date: 2026-12-26

A scanned PDF is a stack of pictures. It looks like text and no search finds a word of it. For one document, Preview is enough. For a folder of contracts, receipts and old papers, Omni reads them all and finds the page.

![ocr:100](A scanned page in Omni: the page, its Markdown and the finished text side by side. This one took an M3 Ultra three seconds.)

## One PDF, with Preview

Open the PDF in Preview, choose File > Export and select Embed Text. Preview reads the pages and puts the text into the file, where any PDF viewer can select it. The option only appears when the file has no text yet. This is [Apple’s own page on it](https://support.apple.com/guide/preview/embed-text-prvw1ddb1cdf/mac).

It is one file at a time, it writes a new file, and you get lines of text, not tables.

## A whole folder, with Omni {steps}

1. Install it with `brew install omni` and add the folder the scans are in. Your files are not changed.
2. Search for what the page says or shows: “lease for the flat, three months’ notice”, “receipt for a coffee machine”. Omni keeps a picture of every scanned page and the text it reads on it, and searches both.
3. Open the result. It says “Page 12”, and the PDF opens at that page.
4. To get the text out, right-click the result and choose Transcribe. Omni writes the document as Markdown, with tables and formulas, beside the page it came from. This needs a second model, 4.5 GB, which it offers to download.
5. Choose Save Markdown... or Copy Markdown.

From a terminal it is `omni ocr scan.pdf > scan.md`.

A number or a code, such as an invoice number, is matched exactly when you type only that.

## How fast it is

A scan of 40 pages is transcribed in 44 seconds on an M3 Ultra, and the first page is there after 12. Pages are saved, so opening the document again takes no time. Indexing pauses while a document is transcribed.

## What it gets wrong

- A misread digit looks as sure as a right one. On one page of field notes in a script typeface it read “7.8 metres” where the page said 4.3. Check figures against the page, which is why the two are side by side.
- Handwriting and faint copies come out worse than print.
- A PDF that asks for a password is not read.
