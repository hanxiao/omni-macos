title: Search the files on your other Mac, by meaning
h1: Search your other Mac
description: Spotlight keeps its index on each Mac. How to search the files on a second Mac from the one in front of you, with file sharing or with Omni, at home or on another network.
short: One search over this Mac and the ones you link with it.
date: 2026-12-26

The file is on the other Mac, the one at home or under the desk. Spotlight will not find it from here: its index [stays on each device and is not shared with your other devices](https://support.apple.com/en-us/102321).

## What macOS does

With [File Sharing](https://support.apple.com/guide/mac-help/set-up-file-sharing-on-mac-mh17131/mac) on, the other Mac’s folders open in the Finder, and you can look through them by name. Whatever you keep in iCloud Drive is on both. Screen Sharing lets you use Spotlight over there.

## With Omni {steps}

1. Install Omni on both Macs with `brew install omni`, and let each index its own folders. Nothing is copied between them.
2. Choose File > Link a Mac... on both. On one, tick the other Mac and click Link. It shows a six-digit code, which you type on the other.
3. Search as usual. Every search also runs on the linked Mac, on its own index, and its results join yours.
4. Open a result. It arrives as a read-only copy.
5. Decide what this Mac gives away: right-click the other Mac in the sidebar for Allow Searching This Mac, Allow Opening Files, Allow Clipboard History and Allow from Other Networks.

## On another network

Two ways, and both keep the files between your Macs:

- A VPN you already use, such as Tailscale. Link by name or address; Macs linked at home find each other over the VPN too.
- A third Mac that is linked with both. Turn on Relay for linked Macs there, in Settings > Linked Macs, and it passes the connection on. It cannot read what it passes.

What a Mac shares with another network is off until you allow it there. Macs talk over TLS 1.3 with keys exchanged when you link them, and no server of ours is involved.

## How fast it is

Your own results never wait for the other Mac, and one that does not answer in time is left out of that search. Between a Mac Studio and a MacBook Air on two different networks, the MacBook’s answers were there in 435 milliseconds, where the Studio alone took 121. A PDF opened in a fifth of a second.

## What it does not do

- Both Macs have to be running Omni, and awake. One that is asleep or off is skipped.
- It works between Macs with Apple silicon. There is no iPhone app.
- When the two Macs use different models, the other Mac’s results are listed as a group of their own instead of being mixed with yours.
