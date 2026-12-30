# Linked Macs: federated search between copies of Omni (2026-10-12)

The plan as agreed with Han, then the findings as they come. A Mac running Omni (A) searches
another Mac running Omni (B) with B's index and B's GPU, and shows B's hits in A's window as if they
were a folder. No server of ours anywhere: discovery is Bonjour on the local network, or an address
the user types (a VPN they already run: Tailscale, WireGuard, an office VPN).

## Decisions (Han, 2026-10-12)

- Opening a remote hit (Open, Quick Look, drag-out) FETCHES the file from B on demand, behind a
  per-link switch on B ("Let <A> open files"). Linking therefore grants read access to what B
  indexes - and only to that: B serves a path only if its index holds it, never an arbitrary path,
  and the clipboard history only behind a switch of its own (2026-12-24, last section).
- Same network (Bonjour) plus link-by-address. No relay server, no rendezvous server. (A linked Mac may carry the
  connection of two others since 2026-12-26: "Through another Mac".)
- Ranking: B's hits are mixed into A's list when both indexes are in the same vector space (B's
  stored space probe against A's, cosine >= 0.999, same dimension); otherwise they are a separate
  group per Mac.

## Pairing

A 6-digit code is 20 bits. Used as a password or a TLS pre-shared key (Apple's TicTacToe sample
does that) anyone who records the pairing tries all 10^6 codes afterwards in about a second.
CryptoKit has no public PAKE. So the code is a SHORT AUTHENTICATION STRING with a commitment, the
construction Bluetooth's numeric comparison and ZRTP use, over a TLS 1.3 channel:

1. A (client) and B (server) open TLS 1.3 with each side's self-signed identity certificate; during
   pairing any key is accepted.
2. A sends `commit = SHA256(nA)` and its name. B answers with its random `nB`.
3. A reveals `nA`; B checks it against the commitment.
4. Both compute `code = SHA256("omni-link-sas" | tls-exporter | keyA | keyB | nA | nB)` -> 6 digits.
   A shows the code; B asks its user to type it. A match proves both saw each other's real key.

A man in the middle runs two TLS sessions and needs both codes equal. On the leg where it is the
server it must pick its nonce before A's is revealed; on the leg where it is the client it commits
before B picks. Either way one code is uniformly random to it: one chance in a million per attempt,
and nothing to work on afterwards. B accepts a pairing request only while its own "Link a Mac"
window is open, so nobody on the network can pop a sheet on a Mac that is not pairing.

Typing the code on B is B's consent to be searched by A. A's sheet carries "Also let <B> search this
Mac", A's consent. Each Mac switches its own grants later; neither can switch the other's.

## Sessions

- Each Mac has a long-term P-256 identity (`link/identity` in Omni's support folder, 0600 - the
  index next to it holds the content anyway). Its ID is the SHA-256 of the public key.
- Every connection is TLS 1.3 (Network.framework) with both certificates checked against the key
  pinned at pairing: forward secrecy, and the record layer is Apple's code. The only cryptographic
  construction we wrote is the pairing step above.
- Bonjour `_omni-link._tcp`: TXT carries the ID only; the service name is the Mac's name only while
  its Link window is open, the opaque ID otherwise.

## Search

- A sends the query text and its filters; B embeds with its own model and searches its own index,
  the same code path as a served search (clipboard history excluded). A picture goes the same way, and
  any other file by A's vector ("A picture each Mac embeds itself", below).
- B's screenshots are files of its index and are answered like any other (Han, 2026-11-10); only
  the clipboard stays out (`AppModel.unsharedFolders`). B attaches each shot's moment (its time,
  the app in front, the stretch of work: `LinkWire.SearchReply.shots`), since A holds no history
  of B's screen; A's session line names B, and the range with no query goes to B only when `macs`
  names it (`listed`). An older B sends no moments and A shows the shots as plain images.
- Remote hits are `omni-link://<peer-id>/<path>` keys on A, handled like `photos://` keys:
  materialized on demand (fetched into a cache, read-only), thumbnails rendered by B.
- A's search never waits: remote calls run on their own queue, never on A's store queue, GPU or
  main thread; local results render as before and remote ones join when they arrive; a Mac past
  its deadline is skipped for that query. On B, one remote search per peer runs at a time
  (latest wins).

## Phases

1. Identity, pairing, the encrypted link, remote search merged into results, sidebar rows with status.
2. A linked Mac's folders as search scopes, the thumbnail cache, opening remote hits.
3. Browsing a linked Mac's folders without a query, Find Similar on a remote hit, `omni search --macs`.

## Proof required

Protocol tests on loopback (pairing, wrong code, a key-swapping relay, an unpaired key, a flipped
byte, an offline or frozen peer, cancel); two isolated instances end to end; A's search latency with
B killed, frozen and unplugged against the feature off; B's own search latency while A queries it.

## Findings (2026-10-12)

- TLS 1.3 with in-memory identities works in Network.framework: `SecIdentityCreate` is public on
  macOS, the certificate is a hand-built DER (v3, no extensions), and both verify blocks decide by
  the peer's key alone. In TLS 1.3 the CLIENT reports ready before the server has judged its
  certificate; a refused client learns it on its first request.
- `connect()` used to cancel every connection when its timer fired, connected or not: every link
  died 10 s in. Found in the two-instance run, not by the unit tests, whose calls all finished
  inside 10 s. `testLinkOutlivesConnectTimeout` now holds a link past the timer.
- A Mac that unlinked another while it was away could never link it again: the other still trusted
  it, so its pairing request reached the linked handler. Pairing messages now reach the pairing
  handler on every connection (`testRelinkWhenTheOtherMacStillTrustsThisOne`).
- The space probe is the loaded model's embedding of the probe text, not the index's stored probe:
  a new index has none until its first pass, which made two same-model Macs "different".
- Two isolated instances on one Mac (`-omni.link.port`, `-omni.link.name`, `-omni.link.bonjour`)
  pair through the real UI paths (perf script `linkpair` / `linkcode` / `linkaccept`; a fresh
  instance needs `linkwindow:open` first, and keeps the files it fetches beside its index, not in
  the installed app's cache). Same model:
  hits mix by score. Nano against small: the other Mac's hits are their own group under its name.
- Search to local results on A (40 distinct queries per arm, ms): link off p50 35.4/36.0, B online
  33.3, B killed 26.8, B frozen (SIGSTOP) 42.5. B's replies join at p50 ~80 ms. A frozen Mac is
  noticed by the ping (15 s + 5 s); a killed one at once.
- Footprint under a watchdog: A 3.2-3.4 GB, B (nano) 3.2-3.3 GB, B (small) 5.9-6.7 GB, flat across
  online and frozen arms and after a frozen B resumes with a backlog.
- `linktool` (a linked Mac with no app) against the real app: search, sources, listing, thumbnails
  and fetch answer (fetched bytes match by SHA-256); refused are /etc/passwd, ~/.ssh, a file on disk
  outside the index, a `..` path, a relative path, a listing of / or above a source or outside one,
  an unknown method, and every request touching the clipboard history (fetch, thumbnail, passages,
  Find Similar, listing, search hits, a search scoped to it). Positive control: a build without the
  clipboard guards returned the clipboard file in search and served its bytes. With "open files"
  off, search answers and fetch is refused.

- ANSWERING ON EITHER UNIT (2026-10-26): `linktool` as the other Mac, an isolated instance on the eval
  bed answering `search` over the link, 30 queries each: GPU p50 6.1 ms (p90 6.8, max 13.8), Neural
  Engine p50 7.0 ms (p90 7.8, max 8.5), no errors. The answer is the served search on `ServedWork`;
  in Neural Engine mode its scan runs on the CPU.

## Agents (MCP and `omni`), 2026-10-12

- `search` covers linked Macs by default (Han); `macs` names some, `[]` or `none` keeps it to this
  Mac. A linked Mac's results come after this Mac's, under its name, with paths on that Mac; an
  offline one gets one line. A folder scope is a folder on this Mac, so it goes nowhere else.
- A served search gives linked Macs 3 s (the window gives them 10 s and never waits): with a Mac
  frozen, `omni search` returned in 3.3 s with "On Studio: No answer."
- `get_linked_file <path> --mac <name>` copies the file here (the same fetch and grant as Open) and
  prints the local, read-only path; path first because the command line takes the first required
  parameter bare. REST /v1/search is unchanged: local only.
- THE WAY TO THE FILE GOES WITH THE PATHS (2026-10-13). An agent searching over MCP got a linked
  Mac's results and reported it "can only see the search snippets": the only mention of
  `get_linked_file` was in the server instructions (many clients never show those to the model) and
  in the `macs` parameter's description. Each "On <Mac>:" header now says how to read its paths -
  `get_linked_file, mac "<Mac>"` over MCP, the full `omni get_linked_file <path> --mac "<Mac>"` on
  the command line - or that the Mac does not allow opening its files; the JSON carries `canOpen`.
  Checked on two linked instances, both grants, MCP over HTTP and the CLI.
- The sidebar folds each Mac like a History day (chevron on hover, kept while folded, state in
  SidebarFolds under "mac:<id>"); no disclosure triangle, which would indent every row.

## A path that is no file, and a screenshot's link (2026-11-13)

- `RemotePath.make` ran the other Mac's path straight onto its id, which holds only for a path that
  starts with "/". A Photos asset there (`photos://...`) made `omni-link://<id>photos://...`, and
  `parse` read the id back as "<id>photos:" (LinkNodeTests.testRemotePath, failing on the old join
  with exactly that). A path with a scheme is joined with a slash now and read back without it; a
  folder named like a scheme (`/Users/x/a://b`) is still a path. Not run through two apps with a
  Photos library: an isolated run is given no Photos source.
- A screenshot travels as before, by its path, for the asking Mac's window; the reply's moment adds
  its link (`ScreenHints.Moment.link`), which that Mac's agents are given instead. The answering
  Mac reads a link back to the path in `similar`, `passages`, `thumb` and `fetch`
  (`LinkResponder.local`), and a fetch asked for by link names the copy by it, with no spaces
  (docs/screenshots.md, "A shot as a link"). Checked with linktool and with two linked renamed
  copies, the asker's agent through `omni`.

## A picture each Mac embeds itself (Han, 2026-12-21)

Text always worked like this: the words go, and each Mac may embed them with its own model. A file went as
the asking Mac's vector, and only to a Mac in the same space, so Nano and Small never searched each other
with a picture. Now the picture goes (`QueryPicture`: its pixels at the size the indexer reads, JPEG at 95%
or PNG where there is transparency, no metadata) and the answering Mac embeds it as its own index's are, kept
with its query vectors by the bytes' SHA-256. `FileQueryRoute` (OmniLink, tested) decides per Mac:

    both on the same model             the vector: it is the same one, and nothing is embedded twice
    another version or size, and new   the picture (with the vector beside it at the same size)
    another version, an older Omni     the vector
    another size, an older Omni        nothing: a 768-wide vector is no use to a 1,024-wide index

A video, a recording or a document goes by its vector as before. Find Similar on a file of a Mac with
another model is that Mac's own search with its stored vector (`similar`), and only that.

THE VECTOR SERVES BETWEEN v5 AND v5.1. 0.22.0 withheld it, on a figure of mine that was wrong: "the same
picture first 15 times in 46" counted its q80, q40 and half-size copies, in the same set, as other
pictures. Counted right it is 46 of 46. On 2,000 COCO pictures, same picture first / how alike the
captions of the top 10 are (1.000 / 0.680 for v5 on v5, Nano; 1.000 / 0.703 Small):

    v5.1 asks v5      Nano 0.970 / 0.677    Small 0.999 / 0.698
    v5 asks v5.1      Nano 0.960 / 0.673    Small 1.000 / 0.695
    v5.1 on v5.1      Nano 1.000 / 0.695    Small 1.000 / 0.698

and every file of the eval bed finds itself first both ways, recordings and videos too (`vecdiff --cross`).
The scores are lower (0.655 to itself on Nano), so such a Mac's results stay a group of their own
(`sharesMedia`) and are not mixed by score. LESSON: a retrieval figure is taken with one right answer a
query in the set, and one that says a shipped path is broken is checked twice.

OLDER OMNIS, unchanged, in both directions (`Space.pictures` says a Mac takes a picture; absent, it is not
sent one): 0.21.0 sends and takes any vector of its width. 0.22.0 compares generations before it sends
or takes one, so it is told its own: `SearchRequest.media` is what that Mac said it was, and its `space` is
answered with its own generation once known (`LinkResponder.noteMedia` moves the service generation, and it
asks again at the next ping, 15 s).

RUN WITH REAL PAIRS, nine re-saved pictures whose originals are on the other Mac only, four asked one way
and five the other:
the right one first 9 of 9 for this build on v5.1 with 0.21.0 on v5, 0.22.0 on v5 and on v5.1, this build on
v5 and on v5.1, this build on v5 with 0.22.0 on v5.1, Nano with Small (both this build), and 0.21.0 with
0.21.0. Nothing between two 0.22.0s on different versions, or Nano and Small with an older Omni on one
side: one Mac updated fixes the first, both the second. An answer 70 ms after the search on the same model,
80-100 with the picture sent; an 81-megapixel photo 0.9 s the first time and 0.2 after.

NOBODY'S SEARCH IS DROPPED FOR A LATER ONE (2026-12-22). The answering Mac ran one search per linked Mac at a time and
refused one that was not the newest: right for typing, and wrong for an agent that asks three things at once
(two came back "superseded"; `servedSearch` does not ask again). A Mac that types cancels what it no longer wants
itself (`resetRemote`, the link's "c" frame), so the lane only keeps the order now. Two real apps, thirty
rounds of three searches at once: 0.22.1 with 0.22.1 60 of 90 with the other Mac's results, now 90 of 90, and
90 of 90 with 0.22.1 asking.

## On more than one network (Han, 2026-12-24)

No relay and no server, still: a VPN the user runs (Tailscale) joins the Macs. Three things were wrong for that.

THE ADDRESS THAT WORKED LAST WAS THE ONLY ONE KEPT. Two Macs linked by a VPN's address that then met at home
kept the home address, and lost each other when they parted. `LinkPeer.addresses` is the last that worked, the
one the user typed (as typed: a name stays a name) and the ones that Mac says it has (`reported`: in the hello,
its reply and every ping's, so a VPN that comes up later is known within 15 s). So a link made at home by
Bonjour works over the VPN with no address ever typed. `reach` starts them 250 ms apart, this network's first,
and takes the first that answers with the pinned key; a stranger at an old address gets a TLS hello and
nothing else, not even this Mac's certificate. Reported addresses are IP literals only, no loopback or
link-local, 16 at most: a linked Mac says where this one will connect. `NWPathMonitor` dials what is offline
when this Mac's network changes, since no Bonjour announces a Mac on another one.

A MAC THIS ONE DOES NOT KNOW GETS ONE SHORT ANSWER. With the Link window closed it was told this Mac's name,
kept its connection 30 s, and had 24 MB buffered for it on each of 16 connections: 0.24.1's footprint rose by
about 150 MB in a run against the real app, this build's by 4. Now: frames of 16 KB at most, one answer and
the connection closes (16 answers with the window open; pairing takes two), and 32 unfinished handshakes at
most. It is not refused in the handshake, which would be less still, because an Omni that was unlinked while
away hears it from that one answer ("Unlinked on ..."), older ones too.
A CANCELLED CONNECTION KEEPS ITS SOCKET WHILE ANYTHING HOLDS THE OBJECT, if its handshake was not done
(`cancel` and `forceCancel` alike; closed at once when released). The 15 s timer that was to close such
connections held each of them until it fired, so a cap that cancelled them closed nothing: it holds them weakly.

WHAT A LINKED MAC MAY DO FROM ELSEWHERE IS ITS OWN GRANT, "Allow from Other Networks", off for links made
before and at home: a stolen laptop could search and open the home Mac's files from anywhere until someone unlinked
it. On for a link made from elsewhere, by whoever typed its code. `LinkNetwork.isHere` decides per connection: this Mac, or
an address inside the network of one of its interfaces, never one through a tunnel (point-to-point: utun, ppp),
and no when it cannot tell. The grants a Mac is told are the ones it can use from where it is, so an older Omni
reads "not sharing"; `hereOnly` says why to a new one. A Mac that shares only at home and was reached over the
VPN is dialled again at its nearby address once Bonjour sees it (`preferNearby`).
What it cannot see: a router that hides where a connection came from (a Tailscale subnet router does, by
default) makes it one from this network. Two subnets of one office are two networks.

Run: tests for each, over this Mac's Wi-Fi addresses with the real rule; two renamed copies linked through
their own windows, this build and 0.24.1 in all four pairings at home, and three from elsewhere, the switch on
and off. Both ends were on one Mac: `-omni.link.elsewhere YES` stands for the other network (it can only
withhold), since a Mac does not reach its own tunnel's address. Not run over a real VPN between two Macs.

RUN BETWEEN TWO REAL MACS (2026-12-24, 0.24.2): a Mac Studio and a MacBook Air on two networks, over SSH with a port
forwarded each way (`-L 51298:localhost:51298 -R 51297:localhost:51297`, the MacBook on `omni.link.port` 51297). Ten searches from the Studio through `omni search --macs`: answers from the MacBook in 435 ms
p50 (121 for the Studio alone), the slowest 2.7 s for a search never asked before, 0.25 s when repeated. A text file came
in 0.07 s, a picture and a PDF in 0.2, a screenshot in 0.4. SSH's connections come from the Mac itself, so to
`LinkNetwork.isHere` this is one network: it did not exercise Allow from Other Networks.

## The clipboard and the timeline of a linked Mac (Han, 2026-12-24)

"clipboard and screen recording ... are quite important for linked macs". Both had been left out on purpose: a linked
Mac's shots were found by search and opened as pictures, with no place and no timeline; its clips were refused outright.

THE CLIPBOARD IS A GRANT OF ITS OWN, "Allow Clipboard History", off for every link until its user turns it on (it holds
what was never meant to be a file), and gone with Allow Searching This Mac. AND THE REQUEST HAS TO SAY IT IS A WINDOW'S
(`clipboard: true` in `SearchRequest` and `PathRequest`): the answering Mac cannot tell a window from an agent, and no
agent is given the clipboard on either Mac. `omni search`, MCP and `get_linked_file` never say it, so an agent is refused
a clip by its path even after the window fetched it; an older Omni never says it either. `RemoteFiles.fetch(served:)`
keeps an agent from joining the window's fetch of the same clip. Taken back, the copies fetched from that Mac are removed.

THE TIMELINE IS THE SAME VIEW ON ANOTHER SOURCE (`ScreenTimelineState.Source`): `shots` lists a day (the days are the
asking Mac's own, by its time zone; names once each, 775 bytes for 15 shots), `shot` sends one frame as a JPEG at full size
(238 KB at 2560 x 1600). Both need Allow Opening Files. A `shot` is looked up by time in the history and compared with
what was asked: its segment is a file name off the wire, and is never opened as one. Looked at only: no delete, and the
menu acts on the picture, not on a path that is on the other Mac. At the newest shot it looks for a newer one every 15 s.
Over loopback a step is 11 ms p50 against 5 for this Mac's own; pictures already sent are kept (64 MB, in memory).

`sources` lists the two only to a Mac that asks for them (`own`): an older Omni would draw them as folders it cannot
open. `LinkedPlaces` lets a row know what it is, so a linked shot is named, described and opened as this Mac's own are,
and a clip has Copy, which puts what it holds on this Mac's clipboard.

A LINKED MAC WAS NEVER TOLD OF A NEW PLACE. The sources were read once a connection, so a folder added later was missing
in the other Mac's sidebar until the link dropped, and a Mac asked just after its launch had answered without its clips
and shots. `placesMayHaveMoved` moves the service generation when the list does, and the other Mac asks again at its next
ping (15 s).

Run: two renamed copies through their own windows (every step above; the other Mac frozen with its timeline open and
back), this build with 0.24.2 in both directions, and `linktool` against the real app for what must be refused: every
method on a clip without the grant, without the flag, and `shot` with made-up segments, places and times. Run between
two real Macs the same evening (0.24.3 on both): the MacBook's timeline, 4,059 shots of that day, and its Clipboard row
open on the Studio.

## Through another Mac (Han, 2026-12-26)

"if A <> B (in whatever mechanism) and B <> C ... so A <> C". Still no server of ours: B is a Mac linked with both.

B CARRIES A CONNECTION, NOT REQUESTS. A opens a stream to C on its link with B (`relay.open`), B opens its other half
on its link with C (`relay.in`), and A and C run their own TLS 1.3 through it, each checking the other's pinned key as
on any link (`LinkRelay`). So C serves, grants and refuses A as itself, by name; B holds bytes it cannot read or
change; and pairing, sessions, grants and every method are the ones there were. Had B asked C on A's behalf, C's user
would have granted B and answered anybody. Network.framework runs TLS over an address and nothing else, so each end
puts its half on a Unix socket in its own temporary folder that takes one connection and is unlinked (`LinkDoor`).

The bytes are "d" frames on the two links, handled in order on the queue, with "w" for bytes taken and "x" for the
end. An end has 1 MB on the way at most and is given more as the other takes them, so B never holds more than that for
a stream, and one that sends past it is cut off. ONE MAC IN THE MIDDLE AT MOST: a stream is taken from, and put on,
direct connections only. A connection through another Mac is from another network (`here` is false), whatever B is on.

"Relay for linked Macs" is B's switch, off by default: on, B tells each Mac linked with it which others it can connect
it with (`RelayMac`, in the hello, the ping's reply and the grants), their names among it. Only Macs whose Omni takes
such connections (`takesRelay`) are told of, so an older one is neither offered nor asked.

LINKING. Han: ask for the six digits when such a Mac turns up, and a switch that never asks. A sheet comes up once
for each Mac, over a main window that is there and never in front of another app; Link shows the code, and the other Mac asks
for it with no Link window open, because B vouches for the key that asks. Not Now, Decline and Unlink are kept
(`refused.json`): nobody is asked again, and nothing links itself again, until the user of the Mac that said so links
it from the map. "Link relayed Macs without a code", off by default (Han has it on, on his own Macs): where BOTH are
set to it they link at once, on B's word for whose key it is. What that gives up: whoever links with B can then link
with this Mac, and a B that lied could put itself in the middle of a NEW link. Each gives the other what it gives B,
never the clipboard. One of the two Macs wanting a code is enough for a code.

THE WAY THAT MEASURES BEST ("make sure the best protocol is selected and used"). A linked Mac can be on this network,
at another address (a VPN, a tunnel), over the direct Wi-Fi link, or behind another Mac. They are dialled a quarter of a
second apart, another Mac 1 s after the rest, and the first to answer is used at once. Then each other way is tried
beside it and timed: the middle of five pings plus 256 KB of noise ("measure"). It moves to one that is quicker by a
third, or where it shares and here it does not; the direct link has to win by twice that, because all else on the Wi-Fi
pays for it; on a network with it, sharing, nothing is tried. Again every 5 minutes, and when Bonjour, a relay or this
Mac's own addresses change, once a minute at most and never while something is being asked. A search asked while it
changes is answered on the old connection. Settings has the user's choice (`LinkPeer.route`).

ONE CONNECTION IS ENOUGH NOW. Each Mac dialled the other and asked only on the connection it had opened, so a Mac that
reached this one and could not be reached (a café, an SSH tunnel with one port forwarded) was offline here with its
connection up. What cannot be dialled back within 1 s is asked on its own connection (`adopt`), older Omnis too.
And a ping whose answer is late does not end a connection on which anything has come since it was sent: the answer
queues behind a file on a slow line.

Measured on one Mac (three nodes): a 2 KB request 0.24 ms through B and 0.10 directly; 4 MB slices 128 MB/s through and
1,400 directly (a Unix socket hands over 8 KB at a time; a gigabit network is 118). B's switch to A and C linked and
online: 214 ms. What B carried, recorded: neither the text of a request nor A's name in it. Three renamed copies of the
app: a served search of Studio through Mini 5 ms p50 (4 this Mac alone); Mini killed, Studio offline after 1.2 s, back
0.8 s after Mini; Mini frozen, offline after 11 s, and three searches meanwhile took the served limit, 3 s, as with any
frozen linked Mac; Studio unlinked stays so.

RUN ACROSS THREE REAL MACS (2026-12-26), the link's code in a small program with random bytes, no app: a MacBook Pro
(M4P), the Studio carrying, a MacBook Air on another network over SSH with ONE port forwarded. Linked by code with the
Studio, the two laptops linked with each other by themselves; 12 MB each way arrived whole; the Studio stopped for 8 s
and everything was back 1 to 7 s after it. Studio to Air through a relay on the Studio itself: 24 ms p50 and 10.5 MB/s,
against 20 ms and 10.7 directly, so carrying costs next to nothing.

STRAIGHT FROM MAC TO MAC. The Studio and the M4P are on one access point and one subnet, and neither gets an answer to
ARP from the other: the Wi-Fi keeps its clients apart, as guest, office and building networks do. No Bonjour, no
address, no link. `includePeerToPeer`, Apple's peer-to-peer Wi-Fi (AWDL; AirDrop and Sidecar use it), reached across
in 0.9 s. So `LinkWiFi`: a second listener and browser, with a Bonjour type of its own (`_omni-near._tcp`), so that an
older Omni does not see each Mac twice.
Han: "if no blocking and macOS native protocol, then yes". It blocks nothing and costs something. Both Macs, four
states in turn, three times each, 120 pings to the router and a 25 MB download in each: every ping answered; the median
4-5 ms throughout; the M4P's p90 4-5 ms with it off and 51-89 with it up, only looking as much as copying (longest 94 and
412 ms); its downloads 20 MB/s off, 17-24 looking, 7-14 while 660-990 MB went across in 30 s. HENCE IT IS UP ONLY WHILE
WANTED (`tendWiFi`): the Link window is open, or a linked Mac that takes it is not on a network with this one; then for a
minute after something changed, and after that for the first 8 s of every minute by the clock, so that both Macs look at
once; and while a connection is on it. Taken down once connected, the radio link went with it and every connection
ended 20 s later. Its own coming and going reaches NWPathMonitor as a change of network, and would have kept it up for
good: only a change of this Mac's addresses counts.
Run on the three Macs with the app's own code: the M4P linked with the Studio over it, no drop in 150 s, 7 ms and
6-7 MB/s; the Studio stopped for 75 s, and the M4P back 20 s after it. ONE RADIO TAKES TURNS between this link and the
router: the M4P through the Studio to the Air took 495 ms p50 where the hops alone took 7 and 21, and the same with the
laptops' Wi-Fi kept awake, and under 1 ms with all three nodes on one Mac. A Mac that carries is best on Ethernet.

ONE SHEET FOR ALL OF THEM ("in one dialog user can configure all, not popup multiple times"). What linked Macs offer is
gathered for 1.5 s and asked about once, every Mac a row: ticked or not, then its own six digits, a field for a Mac that
asks this one, a checkmark or what went wrong. One that turns up while the sheet is there joins it. A vouched Mac has a
pairing slot of its own (a stranger still shares one) and 10 minutes to be walked to; when both users press Link, the Mac
whose id is lower asks. A single Mac keeps the large digits. Four copies round a fifth: one sheet each, three linked in
one go, no second sheet.

THE MAP (Settings > Linked Macs). Han of the first drawing: "the current arrow looks like some academic paper". Light
moves to the Mac that may be searched, blue from this one and green to it, and runs through the Mac in the middle; the
columns below are headed in the same two colours. The Macs are the system's own pictures, by model identifier
(`com.apple.device-model-code`). Each Mac sets what is allowed on it and no other's (Han): the other side is shown as it
last said, with checkmarks that are no controls. It stands still, with marks that point, under Reduce Motion, and stops
while Settings is not the window in front (9% of a core with it in front, 0.2% behind). Since 0.25.4 it is drawn as one
picture of the whole map (`.drawingGroup()`): by itself the drawing's layer followed the lights' glow and stood 16 points
aside for a frame, twice for every light (ui.md, "A part with no middle, the map that stood aside"). The README's picture
of it: `Tools/readme/linkmap.sh <new scratch>` (three copies linked as here, the Air's Settings recorded), then
`uv run Tools/readme/linkmap.py <scratch>`.

Run through three renamed copies: asked, Not Now, Decline and Back from either side, the code typed with the Link window
closed, the user's choice of way, a file fetched through Mini byte for byte, and the Mini, then the Studio, on 0.24.3
(nothing is offered, and the links there were go on). `-omni.link.tellsAddresses NO` keeps two copies on one Mac from
finding each other directly, `-omni.link.model <identifier>` gives a copy another Mac's picture.
