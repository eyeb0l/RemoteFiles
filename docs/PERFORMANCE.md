# Performance

[Documentation](README.md) · [Build and test](DEVELOPMENT.md) · [Operation Avalanche](AVALANCHE.md)

What limits each operation, what was measured from 7 November 2026 on, and how to benchmark a change. Measured on iPhone means a physical iPhone 17 Pro; measured on Mac means the same code on a Mac, which says little about absolute speed on a phone. Raw samples, one-off drivers and saved experiments are no longer in the tree: links below go to commit [`44a44de`](https://github.com/eyeb0l/RemoteFiles/tree/44a44de/docs/performance/), the last to hold them.

## What limits what

| Operation | Limited by | Evidence |
|---|---|---|
| Recursive search, without the Linux helper | Round trips | 330 ms with no added latency, 12.8 s at 40 ms, on the same 364 folders (Mac) |
| Recursive search with the Linux helper | Round trips to set it up, then the server's disk | About 9 round trips before the first line, from about 35. On a cold, slow disk the server's reads take the rest (Mac) |
| Saved indexes | Round trips per file | About 4.4 each; reads overlap, up to 32 at a time |
| Contents search over SFTP | Round trips per file, overlapped across folders, as for an index | 500 files in 144 folders at 40 ms: 3.4 s, from 22.9 s; an index of the same files takes 3.7 s (Mac). [Details](#live-content-searches-listing-ahead-while-reading) |
| Offline folders | Round trips per file, overlapped, with folders listed four ahead | About 5 each on one shared channel, 16 files at once, where it was 11 each in turn. 50 small files at 40 ms: 1.4 s, from 22.1 s; 400 tiny files in 25 folders at 150 ms: 21.9 s, from 25.5 s with folders listed in turn (Mac). [Details](#offline-folders-one-channel-sixteen-files-at-a-time), [listings](#offline-folders-listing-ahead-while-files-run) |
| Downloading many small files | Round trips per file | About 6 each, now overlapped up to 16 at a time on the queue's one channel, with at most 192 KiB between them so that browsing keeps its share of the link. 100 files of 8 KB at 40 ms: 2.2 s, from 25.3 s (Mac). [Details](#small-downloads-side-by-side-30-december) |
| Opening a connection | The protocol | 9 round trips at 40 ms to the first rows, all but one fixed by SSH, the server or SFTP. [The ledger](#connection-setup) |
| Opening a file or small folder | Round trips | 3.5 to 10 round trips each before this work |
| Following a link, in a folder or a document | Round trips | 1 for a link row and 2 for a document's link, from 2 and 4. [Details](#an-audit-of-what-was-left-11-november) |
| Opening a very large folder (first frame) | SwiftUI on the main thread | 2.6 s stall at 50,000 rows (iPhone); none of it in sorting, the network or layout of the data |
| Listing 10,000 names on OpenSSH | The server | 850 ms, of which about 18 ms is client CPU (Mac) or 80 ms (iPhone). `sftp-server` looks up the owner and group of every entry |
| Preparing rows | Formatting, then sorting | 127 ms per 10,000 rows on iPhone, over half of it formatting sizes and dates no one was looking at |
| Downloads over a fast, distant link | The read window | Fixed at 16 reads, at most 1 MiB per round trip. On iPhone from a wired Mac at 150 ms added, 5.3 MiB/s fixed at 16, 13.2 growing, 15.2 fixed at 64; on a full link a fixed 64 gains 4% and makes folder taps 1.7 times slower. [Details](#read-window-pacing-on-the-phone-at-150-ms-keep-transferpacing) |
| Downloads from a distant Linux server | The server's TCP, before the read window | On iPhone with 150 ms on the packets, a fixed 64 carries 12.4 MiB/s at the default 4 MiB send buffer limit and 15.5 MiB/s at 32 MiB; growing reaches 11.5. After a 5 s pause with slow start after idle on, the next transfer's first MiB takes 0.7 s longer whatever the window. [Details](#starting-at-the-last-transfers-window-in-the-download-queue) |
| Downloads from the MacBook Air to this phone | The mesh node forwarding between two of its wireless clients | Plain TCP from the Air is no faster than SFTP, 7 to 14 MiB/s. From the wired Mac mini the same phone reads 77 MiB/s of plain TCP and 58 to 67 MiB/s by SFTP, and the Air sends the mini 95 MiB/s. The client used 7% of one core. [Details](#the-phones-download-cap-not-the-client) |
| Scrolling | Nothing that grows with the folder | At 120 Hz, 8 to 10% of frames miss one refresh, and none misses two, at 100 rows as at 50,000 (iPhone) |

Memory layout was not the limit on anything a person waits for, except sorting by date, size and kind. It's the one place a data-layout change made a large difference.

## What changed, and why

Each entry names the bottleneck, the evidence and the cost accepted.

**One shape for every folder row.** A condition at the top of a List row, including the one inside `WorkspaceLink`, made SwiftUI build every row to count them. The rows are now one `Button` with a varying action, chevron and menu. Measured directly, at 20,000 rows on iPhone: one shape 25 ms, `if`/`else` 175 ms, `WorkspaceLink` 548 ms. A custom view struct around the condition did not help (736 ms); neither did the row content, identifier type or context menu matter. *Cost:* rows push programmatically, so the row highlight doesn't linger through the push, and the chevron is drawn by the app. `FolderView.swift` says why, so the condition doesn't return.

**Fewer round trips.** Requests that can be answered together are sent together and judged afterwards in the order that makes them safe: root confinement still comes before a version match. Listings and reads return without waiting for `CLOSE`; a failed close still retires the channel. A known size ends reads exactly at the end of the file. Directory reads top up from half a window, because every read outstanding at EOF must be drained. *Cost:* five small additions to vendored Citadel ([provenance](../Vendor/Citadel/UPSTREAM.md)), and a failed close is no longer reported as the read's failure, only by retiring the channel. Reads still wait for the post-`OPEN` boundary recheck before any bytes move.

**Rows while a folder arrives.** With nothing on screen, rows appear 100 ms after the first batch if the rest hasn't come, and again each time they grow by half. Links resolve afterwards. The listing limit rose from 10,000 to 250,000 entries, and its deadline now extends while replies keep arriving. *Cost:* partial rows can move while **Updating…** shows. A folder already on screen is unaffected. On iPhone at 50,000 entries the updates cost 2 hitches, the longest frame 57 ms, against a single 2.6 s stall before.

**Search.** Walks list 8 to 64 folders at once, paced by how quickly the server answers. They skip link resolution except for matches and use their own SFTP channel, which prefetch now shares instead of opening one per folder. The screen refreshes at most ten times a second. *Cost:* a second idle `sftp-server` per session once used, and if a server stalls, more listings time out together. A sweep at a fixed 40 ms took 12.7 s at 4 folders, 6.5 s at 8, 3.4 s at 16, 1.9 s at 32 and 1.3 s at 64.

**Data layout, by candidate.** Benchmarked on iPhone at 10,000 and 100,000 rows; [the experiment](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-07/FolderLayoutExperimentTests.swift.txt) checks each candidate's output against the current code.

| Step | Candidates (ms, 10,000 / 100,000 rows) | Chosen |
|---|---|---|
| Sort by name | Current 46 / 778. Keys with `String` 27 / 416. Keys with `NSString` and locale 84 / 1,190. Keys with `CFString` **17 / 255** | `CFString` keys. Reverse if `testNameOrderMatchesTheDefinition` ever fails: the flags restate what `localizedStandardCompare` does |
| Sort by date | Current 26 / 385. Keys, ties by position **1.2 / 17** | Keys. Rows are already in name order, so no name is compared again. Size and kind follow |
| Filter | Foundation 10.7 / 127. Per-row byte check **2.9 / 32**. One lowercase buffer, `memmem` and an offset table 2.7 / 28, plus 0.7 / 8 to build | Per-row check: the buffer ties, because the 15% of names that aren't ASCII still go to Foundation, and it costs memory and upkeep |
| Row storage | `RemoteEntry` 160 bytes, fields read by every row and by almost none together. Hot/cold, 72 bytes with one reference | Hot/cold, with formatted strings no longer stored and the hidden-free case sharing a buffer. An AoS of small structs is what SwiftUI needs, so SoA wasn't pursued |

Foundation still decides every name the byte check can't rule out, so results don't change. *Cost:* row descriptions are worked out on demand at about 8 µs each, only for rows shown.

**Transfers.** The read window starts at 16 and grows to 64 towards 1.5 × what the link delivers per round trip, using the shortest latency seen so queueing doesn't inflate it. A queued download starts at [the window the one before it settled at](#starting-at-the-last-transfers-window-in-the-download-queue). Progress reaches the main actor at most ten times a second. *Cost:* up to 4 MiB in flight and an 8 MiB SSH receive window. Browsing during a transfer did not suffer, at any tested speed.

## Results

Medians, with interquartile ranges in brackets for the phone; the Mac's, and 95th percentiles, are in the raw samples. Before is `616a7a3` with the harness added; after is this change. Builds were interleaved, because run order has misled comparisons here before.

### iPhone 17 Pro, iOS 27.2, no network

Release with testability enabled, two interleaved passes of five runs.

| Measure | Rows | Before | After | Change |
|---|---:|---:|---:|---:|
| First rows on screen | 1,000 | 135 ms (134-137) | 109 ms (106-122) | −19% |
| | 10,000 | 542 ms (538-545) | 126 ms (119-137) | −77% |
| | 50,000 | 3,850 ms (3,582-4,133) | 215 ms (201-236) | −94% |
| Longest main-thread stall meanwhile | 10,000 | 351 ms (338-354) | 53 ms (17-74) | −85% |
| | 50,000 | 2,627 ms (2,494-2,806) | 17 ms (17-48) | −99% |
| Memory taken by the screen, worst run | 10,000 | 149 MB | under 1 MB | |
| | 50,000 | 677 MB | 10 MB | |
| Preparing rows | 10,000 | 127 ms (125-150) | 19 ms (18-20) | −85% |
| | 100,000 | 1,326 ms (1,247-1,400) | 244 ms (243-246) | −82% |
| Row array storage, without name and path strings | 100,000 | 95 MB | 14 MB | −85% |
| Filter, no matches | 10,000 | 12.9 ms (12.1-13.8) | 2.8 ms (2.8-2.9) | −78% |
| | 100,000 | 137 ms (132-142) | 30 ms (29-30) | −78% |
| Sort by date | 100,000 | 421 ms (404-436) | 18 ms (18-19) | −96% |
| Sort by kind | 100,000 | 1,684 ms (1,622-1,736) | 34 ms (34-35) | −98% |

The memory cases are the first run of each size, since later runs reuse what the first left behind; the before figures are from that same pattern.

### iPhone 17 Pro over Wi-Fi to OpenSSH on a Mac

Through Tailscale on a direct LAN path, about 7 ms but often worse, with nothing added and with 40 ms added. Two interleaved passes of three runs.

| Measure | Added | Before | After | Change |
|---|---:|---:|---:|---:|
| Open a 10-entry folder | 0 | 42 ms (39-46) | 31 ms (29-33) | −26% |
| | 40 ms | 167 ms (164-170) | 114 ms (113-115) | −32% |
| First rows, 9,900 entries | 0 | 1,071 ms (1,062-1,077) | 150 ms (144-156) | −86% |
| | 40 ms | 1,208 ms (1,181-1,228) | 256 ms (251-256) | −79% |
| List a folder of 256 links | 0 | 305 ms (304-308) | 161 ms (158-170) | −47% |
| | 40 ms | 1,081 ms (1,072-1,095) | 313 ms (296-316) | −71% |
| Read a 50 B file | 0 | 45 ms (45-48) | 25 ms (23-27) | −44% |
| | 40 ms | 263 ms (259-271) | 112 ms (111-114) | −58% |
| Read a file by document link | 0 | 86 ms (83-86) | 35 ms (33-39) | −59% |
| | 40 ms | 482 ms (481-485) | 221 ms (219-226) | −54% |
| Search 364 folders | 0 | 3.7 s (3.7-3.7) | 0.79 s (0.69-0.89) | −79% |
| | 40 ms | 15.7 s (15.7-16.6) | 1.25 s (1.24-1.28) | −92% |
| Search 1,000 larger folders | 0 | 13.4 s | 5.6 s | −58% |
| | 40 ms | stopped at 648 folders, 30 s | all 1,000, 5.2 s | |
| Open a folder during that search | 0 | 245 ms (216-268) | 31 ms (27-36) | −88% |
| | 40 ms | 392 ms (381-405) | 111 ms (106-115) | −72% |
| Prefetch six folders | 0 | 458 ms (454-467) | 185 ms (175-193) | −60% |
| | 40 ms | 2,294 ms (2,275-2,297) | 712 ms (690-830) | −69% |
| Connect and list | 0 | 165 ms (163-167) | 147 ms (143-167) | −11% |
| | 40 ms | 607 ms (598-607) | 537 ms (533-550) | −11% |
| Download 64 MiB, 6 alternating pairs | 0 | 6.1 MiB/s | 6.2 MiB/s | **no measurable change** |

Downloads: the link limits them here, and pairs ranged from 0.65 to 1.41 times the baseline. An earlier, less tightly paired run suggested a 22% loss at no added latency and a 40% gain at 40 ms; those differences were within what the link did between passes, so neither is claimed. Listing 1,000 entries showed +13% at no added latency while opening the same folder showed −26%: that one is noise too.

### Mac mini (M2, 8 GB), macOS 27.2, loopback OpenSSH through a delaying proxy

This is where a link fast enough to show the read window exists. The proxy models fixed delay and an optional rate, with no loss or jitter, so use it to compare revisions and not to predict field results.

| Measure | Condition | Before | After | Change |
|---|---|---:|---:|---:|
| Download 64 MiB | 5 ms | 108 MiB/s | 231 MiB/s | +114% |
| | 40 ms | 18 MiB/s | 45 MiB/s | +153% |
| | 150 ms | 5.3 MiB/s | 14 MiB/s | +171% |
| | 40 ms, 100 Mbit/s | 10.7 MiB/s | 11.0 MiB/s | +3% |
| | 150 ms, 100 Mbit/s | 5.3 MiB/s | 9.1 MiB/s | +74% |
| Progress updates, 64 MiB | 40 ms | 1,026 | 10 | |
| Open a folder during a download | 40 ms, 100 Mbit/s | 247 ms | 167 ms | −32% |
| | 150 ms, 100 Mbit/s | 471 ms | 331 ms | −30% |
| Read 2 MB | 40 ms | 365 ms | 96 ms | −74% |
| Search 364 folders | 5 ms | 1.86 s | 0.36 s | −80% |
| | 40 ms | 12.8 s | 0.91 s | −93% |
| | 150 ms | stopped at 252 folders, 30 s | all 364, 3.2 s | |
| List 100,000 entries | none | failed, over the limit | 12-20 s, 100,000 entries | server-bound |
| Search 1,000 larger folders | none | 3.4-3.6 s | 3.6-3.9 s | 0 to +15% |
| Download 64 MiB | none | 490-530 MiB/s | 320-390 MiB/s | −21 to −40%, noisy |

The last two rows got worse with no latency at all, a condition no phone has; by 5 ms both have turned into large gains.

## Follow-ups, 7 November

The five opportunities this work left, each treated as a hypothesis. Before is `b9bdcd1`'s code with the follow-ups' benchmark scenarios added; after is the follow-ups. Pairs were interleaved or alternated, and the order reversed every other pass.

The Linux server is a disposable QEMU guest on the Mac mini: Ubuntu 24.04, Linux 6.8, OpenSSH 9.6p1, Python 3.12, forwarded to loopback only. The existing [Linux acceptance suite](../Tests/LinuxSearchAcceptance/README.md) passed on it before anything was measured, and passes after, with two new tests.

### The Linux helper: adopted

**What limited it.** The helper was slower than the SFTP walk it was meant to beat: 1.56 s against the walk's 0.91 s for 364 folders at 40 ms (Mac), and the walk's first match came at 0.27 s. Timing it at three latencies put its setup at about 35 round trips, not 10 + 2 per descriptor: finding the root's descriptor took a directory listing of `/proc/PID/fd` twice, a READLINK and a REALPATH per descriptor in turn, and the results waited for the channel to close.

**What changed.**

- *Setup in four round trips.* Requests that don't depend on an earlier answer go together, judged in the same order as before. Descriptors are found by READLINK by number, up to 32, either side of the root's OPEN, all in one batch. The checks are unchanged: one new descriptor, leading to the root by READLINK and REALPATH, with its inode, mount and namespace compared by the helper before it reads anything, and the root held open until the helper exits. A server that answers out of order can only fail the one-new-descriptor test, which falls back to the walk; so does one with more than 32 descriptors open. The channel closes in the background.
- *Results as they're found.* The helper writes a line after a folder, at most ten times a second unless 64 KiB have piled up, and the app decodes each one off the actor and event loop, checking every candidate and every limit across lines as before. At the match limit the app stops listening and the helper ends at its next write. If the helper gives up part way, the walk that follows doesn't repeat what was already shown and counts it towards the limit. Duplicate checks now compare bytes, so two Unicode spellings of a name in one folder no longer make a response invalid.
- *Less work on the server.* A name that doesn't match takes no system call: the directory already says what each entry is. Only folders are sorted, and the binary check runs in C. Run on the guest directly, 91,000 entries took 74 ms instead of 341 ms warm, and 146 ms instead of 511 ms with its cache emptied.

| Search, Mac → guest through the proxy | Added | Before | After | First result after | SFTP walk, total (first) |
|---|---:|---:|---:|---:|---:|
| 364 folders, names | 0 | 45 ms | 30 ms | 28 ms | 71 ms (3) |
| | 40 ms | 1,571 ms | 460 ms | 458 ms | 910 ms (271) |
| | 150 ms | 5,236 ms | 1,467 ms | 1,464 ms | 3,147 ms (936) |
| 1,000 folders, 91,000 entries | 0 | 387 ms | 85 ms | 17 ms | 636 ms (14) |
| | 40 ms | 1,892 ms | 511 ms | 436 ms | 1,635 ms (276) |
| | 150 ms | 5,533 ms | 1,513 ms | 1,427 ms | 5,959 ms (953) |
| Contents, 500 files, a word in all of them | 0 | 277 ms | 78 ms | 16 ms | |
| | 40 ms | 1,794 ms | 507 ms | 438 ms | 30.1 s, stopped at 167 matches |
| | 150 ms | 5,476 ms | 1,494 ms | 1,425 ms | |

Pipelining alone took the 364 folders at 40 ms from 1,555 ms to 477 ms and the 1,000 folders from 1,903 ms to 787 ms; streaming and the helper's own speed did the rest. With a cold, slow disk (the guest's second drive held to 150 operations a second, cache emptied before every sample, so this is a model and not a real disk), at 40 ms:

| Search, cold modelled disk | Before | After | First result before | First result after |
|---|---:|---:|---:|---:|
| 1,000 folders, names | 9.60 s | 8.34 s | 9.33 s | 0.50 s |
| Contents, 500 files | 5.69 s | 4.51 s | 5.56 s | 0.45 s |
| 364 folders, names | 4.06 s | 2.94 s | 3.92 s | 0.56 s |

On iPhone, over Tailscale to the same guest, six samples each in alternating pairs:

| Search, iPhone → guest | Added | Before | After | First result after |
|---|---:|---:|---:|---:|
| 364 folders, names | 0 | 484 ms | 235 ms | 231 ms |
| | 40 ms | 1,876 ms | 607 ms | 603 ms |
| 1,000 folders, names | 0 | 957 ms | 267 ms | 145 ms |
| | 40 ms | 2,191 ms | 623 ms | 532 ms |
| Contents, a word in all 500 files | 0 | 2,924 ms | 1,654 ms | 163 ms |
| | 40 ms | 3,410 ms | 1,053 ms | 552 ms |

Results were the same in every run: the same matches, in the same counts. *Cost:* five more lines of vendored Citadel ([provenance](../Vendor/Citadel/UPSTREAM.md)), an output protocol of one line per batch, and results ordered by batch: within a batch in the app's natural order, nearer folders first, and between batches in the server's, which sets accents and case aside as the app does but can differ for some scripts. A folder is never split between batches, so which matches are kept at the limit follows the app's order within each folder; a single folder with many matching files shows nothing until it's done. The walk still shows its first match sooner at 40 ms (271 ms against 458 ms), because the helper must prove the root's identity before it reads anything. *Would reverse it:* a server where the descriptor scan or batching falls back when it didn't before; the acceptance suite catches the first on Linux.

Not tried: opening the exec channel during the identity checks, about one round trip; keeping the checked root and its channel between searches of the same folder, about six of the nine round trips, at the cost of holding a directory open on the server between searches.

### Connection setup: nothing to adopt

**The hypothesis was wrong.** Sending the subsystem request and `INIT` together saves nothing, because the app already does it: Citadel completes the request's promise when it's written, not when it's answered. Seven server implementations behaved identically either way, with every round succeeding: 80 each with nothing added and 48 each at 40 ms ([probe](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-07-followups/SFTPServerCompatibilityProbeTests.swift.txt)): about 92 ms to open a channel on all but OpenSSH, and 137 ms on OpenSSH. OpenSSH's extra round trip is its own: it opens a session channel with a window of zero and widens it only once the subsystem has started, so `INIT` can't go sooner (the others open with 24 KiB on Dropbear, 2 MiB on AsyncSSH, SFTPGo and MINA, and 4 GiB on ProFTPD). The fear that a server might hang on early `INIT` isn't new risk, then: the app has always sent it early.

The servers were OpenSSH's `sftp-server` and `internal-sftp`, Dropbear 2022.83 with `sftp-server`, ProFTPD 1.3.8b `mod_sftp`, Paramiko 2.12, AsyncSSH 2.10, SFTPGo 2.7.6 and Apache MINA SSHD 2.15. Dropbear and Paramiko can't be reached with the app's algorithms (Paramiko has no AES-GCM), so they were probed with Citadel's wider set, which is no longer vendored.

<a id="connection-setup"></a>Where a cold open's time goes, counted from a [trace](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-07-followups/connect-and-list-trace-40ms.txt) at 40 ms (the proxy hides TCP's handshake, one more):

| Round trip | What | Can the app save it? |
|---|---|---|
| 1 | Version banners | No |
| 2 | Key exchange | Already overlaps the client's offer |
| 3 | New keys, service request | Only by sending authentication unasked, which needs a change to NIOSSH's state machine |
| 4 | Signed authentication | No |
| 5 | Channel open | No: the request needs the server's channel number |
| 6 | Subsystem, and OpenSSH's window | No |
| 7 | `INIT` and the server's version | See below |
| 8-9 | The folder: REALPATH and OPENDIR, then reads | Already together |

**Measured, not adopted: the first requests with `INIT`.** Letting a channel's first requests follow `INIT` without waiting for the server's version saves a round trip on every implementation above, and every one of 320 rounds with nothing added and 192 at 40 ms succeeded ([0 ms](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-07-followups/probe-first-requests-0ms.txt), [40 ms](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-07-followups/probe-first-requests-40ms.txt)): a channel and its first listing took 271 ms instead of 316 ms on OpenSSH, and about 230 ms instead of 278 ms on the others. It was left out because the app reads a failed subsystem or version as a failed *open*, and decides on that whether to fall back from server search and whether to share a channel; with requests in flight, the failure would surface as a failed listing instead. It's also one round trip in nine on a cold open, for servers no one here can test, like Bitvise or Synology's. *Would reverse it:* a version check that runs before any reply is used, with the same fallbacks, and evidence from a closed-source server.

### Offline folders and saved indexes: `FolderWalking` rejected, reads overlapped instead

**The hypothesis was wrong on both counts.** Saved indexes already list through `FolderWalking`. For offline folders, the walk's listings changed nothing: 22.09 s against 21.99 s for 50 files at 40 ms, and 18.52 s against 18.37 s for a folder of 256 links, where skipping link lookups should help most. A folder tap during an offline download was already unaffected, at about 90 ms. What limits both is each file's round trips, taken one at a time: about 4.4 for a search or index read, about 10.7 for an offline file, most of them the file's own channel.

**Adopted: reading ahead.** A content walk and an index build start reading the files they'll reach next, so the round trips overlap. Each read keeps its own confinement checks and files are still handled strictly in order. Files are offered and started in the walk's order, so a read under way is always for a file after the current one, and each read's limit is charged to the walk as it starts and stays charged if it's never used: the file and byte limits hold for everything sent. After the deadline nothing new starts, but a read that has already finished is kept. Reads move to the walk's channel, so they can't queue ahead of browsing or retire its channel. The window is 32 files and 2 MiB of expected bytes, because a read's deadline includes its wait behind the others. An index build lists every folder before reading: the walk can't take more listings while it reads, and reads started in the order they'll be wanted waste no slots. It keeps only the files the file limit lets it read, and stops listing once it has one more than that, where its reads would stop.

| Mac → guest through the proxy | Added | Before | After |
|---|---:|---:|---:|
| Saved index, 500 files in 101 folders | 0 | 564 ms | 201 ms |
| | 40 ms | 30.1 s, stopped at 166 of 500 | 3.4 s, all 500 |
| | 150 ms | 30.3 s, stopped at 48 of 500 | 11.8 s, all 500 |
| Contents over SFTP only, a word in all 500 | 40 ms | 30.1 s, 167 matches | 13.6 s, all 500 |
| Contents over SFTP only, a word in 32 | 40 ms | 30.2 s, 14 matches | 15.4 s, all 32 |
| A folder tap meanwhile | 40 ms | 90 ms | 90 ms |

| Index at 40 ms, by window | 4 | 8 | 16 | 32 | 64 |
|---|---:|---:|---:|---:|---:|
| Offered as listed | 30.1 s, stopped | 26.9 s | 20.6 s | 5.4 s | 2.2 s |
| Offered in the order wanted | 25.3 s | 12.3 s | 6.4 s | 3.5 s | 2.1 s |

Name searches, which read nothing, didn't change. A first version offered files as folders arrived and charged reads only when used, which a review showed could exceed the limits; offering them in the walk's order and charging at once [measured the same](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-07-followups/read-ahead-limits-fix.jsonl): an index at 40 ms in 3.60 s against 3.43 s, and content searches in 13.1 s and 13.9 s against 13.6 s and 14.7 s. *Cost:* up to 32 reads and their results held at once, within the byte budget; an index shows only folder counts until its listing is done; a live search reads ahead only about a folder at a time, since its walk can't take listings while it reads. *Would reverse it:* reads timing out on a slow server that read one at a time in time, which the 2 MiB cap is there to prevent.

Not tried: offline folders, whose files each open their own channel for about four of their 10.7 round trips. Sharing one channel, or downloading a few at once, is the next step there. *Done on 8 November: [both](#offline-folders-one-channel-sixteen-files-at-a-time).*

### Measurement gaps: closed

**120 Hz.** An iPhone holds an app's display links to 60 Hz unless its Info.plist sets `CADisableMinimumFrameDurationOnPhone`, so no change to the test could have shown more. A benchmark build now adds it to its own host only, and the test records the median, 99th percentile and the share of frames that miss a refresh. On iPhone at 120 Hz, the median frame is 8.3 ms and the 95th and 99th percentiles 16.7 ms, at 100, 1,000, 10,000 and 50,000 rows alike: 8 to 10% of frames miss one refresh, none misses two, and the 100-row control misses as many as 50,000 rows. Asked for 60 Hz in the same build, the median is 16.7 ms. The app itself doesn't set the key; Apple documents it as lifting the limit for an app's own display links and animations, not for system scrolling.

**Peak memory while listing.** The kernel keeps a peak footprint for each process that never goes down, so a fresh process that lists once can read the listing's true peak; the benchmark now records it when run with `--only list.100000` alone. Listing 100,000 entries peaks at 37 MB on iPhone, over Tailscale to the guest (the heap sampler had said 31 MB), and 39 MB on the Mac (sampler: 12 MB). Instruments' Allocations, attached on iPhone over the same three listings, recorded 1.15 GB allocated in 1.26 million allocations, nearly all short-lived: about 3.8 KB and four allocations per entry each listing, with 5 MB live at the end ([statistics](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-07-followups/iphone-list100000-allocations-statistics.xml)). `xctrace` can't export a peak from the command line, which is why the kernel's figure is the one reported. The churn costs no time anyone waits for: the server sets the pace of a large listing.

## The phone's download cap: not the client

Why phone downloads stayed below the link. The phone was on the home Wi-Fi with two OpenSSH fixtures: one on the MacBook Air, also on Wi-Fi, and one on the Mac mini, on gigabit Ethernet, through a loop of `nc` because Little Snitch lets `nc` take LAN connections but not the fixture. A cable gives no path: an app can't reach the Mac through the device tunnel. Each figure is the median of 3 or 4 rotations of 64 MiB in one process ([raw](https://github.com/eyeb0l/RemoteFiles/tree/44a44de/docs/performance/2026-11-07-download-cap)).

| iPhone ← server | Plain TCP | SFTP |
|---|---:|---:|
| Mac mini, wired | 77.1 MiB/s | 58.5 MiB/s |
| MacBook Air, wireless | 7.1 to 8.7 MiB/s | 8.3 and 9.9 MiB/s |

**The cap is the Air-to-phone path.** Both are wireless clients of one mesh node, and traffic between two such clients is slow whatever sends it: the Air also sends the mini's Wi-Fi address 17 MiB/s and its Ethernet address 63 to 65. No client can change that. Use the mini for phone measurements.

**It isn't the proxy, the client's CPU or SSH.** OpenSSH's own `sftp -R 16 -B 65536` through the same 150 ms proxy moved 6.0 MiB/s, at the bound of a 16-read window. On the phone the NIO event loop thread, which decrypts and parses every byte, was busy 7% of one core during downloads at 7.2 to 7.6 MiB/s, and every other thread under 1%.

**An earlier comparison on that path showed nothing.** It found no difference between a fixed window and a growing one because `TransferPacing` grows only when 1.5 × what a round trip delivers exceeds the window, and the Air's path never delivered that much: both arms ran at 16. From the mini, growing reached 41.1 MiB/s against 37.0 fixed at 16 with nothing added, and 25.7 against 13.2 at 40 ms. [At 150 ms](#read-window-pacing-on-the-phone-at-150-ms-keep-transferpacing) it was measured again with more samples.

*Would reverse it:* plain TCP over some phone path clearly beating SFTP over the same path, or two streams beating one where one SFTP connection is used.

## Offline folders: one channel, sixteen files at a time

8 November. Before is `e5087b4` with the new scenarios added (`a24282a`, the only commit both builds share); after is this change. Both ran on the Mac mini against the loopback OpenSSH fixture through `latency_proxy.py`, alternating processes and reversing the order on the second pass ([driver](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-offline/paired.sh.txt)). No phone was used: these are proxy measurements on a Mac, not iPhone results.

**What limited it.** Each file paid about 11 round trips, one file after another: opening its own channel, the subsystem and OpenSSH's window, `INIT`, the two `REALPATH`s, `OPEN`, the post-open recheck with `FSTAT`, the read, `CLOSE`, and waiting for the channel to close. Four of those are the channel. At 40 ms the 50 small files took 22.1 s, 440 ms each, and 400 tiny files 170 s; a channel per file also meant a server process per file.

**The candidates**, each switchable in one process (`OfflineBenchmarkArm`), 40 ms, two rotating passes. The rows for one and four files at a time are an earlier build that gave every overlapping file 1 MiB; the arms are kept in the harness.

| Arm, 40 ms | 50 small | 400 tiny | Mixed, 25.8 MiB | Channels | Folder tap |
|---|---:|---:|---:|---:|---:|
| A channel per file, one at a time (before) | 22.1 s | 170 s | 20.8 s | 1 per file | 95 ms |
| One shared channel, one at a time (A) | 13.0 s | 96.8 s | 12.3 s | 1 | 93-95 ms |
| A channel per file, four at a time (B) | 5.9 s | 44.8 s | 7.9 s | 1 per file | 94-97 ms |
| One shared channel, four at a time | 3.8 s | 26.6 s | 5.1 s | 1 | 92-98 ms |
| One shared channel, eight at a time | 2.2 s | 13.8 s | 4.2 s | 1 | 90-93 ms |

Sharing the channel and overlapping files each help, and together they help most; B also needs as many channels as files at once, which a server that limits channels may refuse. Overlap on one channel was then swept at 4, 8 and 16 files ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-offline/sweep-files-at-once-0-5-150ms.jsonl)): at 150 ms the 400 tiny files took 87.9 s, 45.6 s and 25.5 s, and at 0 ms 588, 512 and 493 ms. Sixteen was chosen: at that point a folder listing, still one at a time, costs about as much as the files' reads, and searches already keep 32 reads open on one channel.

**What changed.**

- *One channel per save.* A folder's files share an SFTP channel of their own, opened by the first and closed when the save ends. Each file sends exactly the requests it sent on a channel of its own, in the same order and judged the same way, including the post-open recheck before any byte is read. A file refused for any reason closes only its handle; a deadline or cancellation closes the channel, and the file's caller still waits for it to drain, with the socket closed after the same grace period if it doesn't. Listings stay on the browsing channel, as before. The channel count is unchanged: browsing's plus one for transfers.
- *Up to 16 files at once, with the outcome of one at a time.* Files start in the walk's order and are committed in it, each against the byte limit it would have had saved one after another, and the first failure in that order is the one reported, after everything started before it has finished. A file overlaps others only if its listed size is at most 1 MiB; it's given its size in whole reads plus one more, from a pool of 4 MiB, the most one growing transfer has in flight, and its window doesn't grow. Reads never go a byte past their limit, so overlapping files never hold more than that between them. Larger files, and files of unknown size, run alone as before, with the exact limit and the growing window. A file that grew past its share since it was listed is saved again alone when its turn comes, and what came after it is redone, so staging never holds more than the byte limit. A transport without batches (Demo, older adapters) still saves one file at a time.
- *Progress ten times a second.* Overlap would have sent a folder's progress to the main actor thousands of times a second, as transfers once did; it now reports at most ten times a second, as they do, and always at once for the first finished file and the finished folder.

### Results

Medians, 4 samples at 0, 5 and 40 ms and 2 at 150 ms; ranges in brackets.

| Save, whole folder | Added | Before | After | Change |
|---|---:|---:|---:|---:|
| 50 small files, 11 folders | 0 | 222 ms (219-226) | 81 ms (79-86) | −64% |
| | 5 ms | 3.96 s (3.95-3.98) | 0.25 s (0.25-0.25) | −94% |
| | 40 ms | 22.1 s (22.05-22.27) | 1.53 s (1.51-1.54) | −93% |
| | 150 ms | 74.5 s (74.4-74.5) | 4.97 s (4.96-4.99) | −93% |
| 400 tiny files, 25 folders | 0 | 1.55 s (1.53-1.57) | 0.50 s (0.50-0.51) | −68% |
| | 5 ms | 30.5 s (30.1-30.6) | 1.36 s (1.35-1.37) | −96% |
| | 40 ms | 170 s (169.5-170.0) | 7.7 s (7.67-7.73) | −95% |
| | 150 ms | 573 s (573-573) | 25.5 s (25.5-25.5) | −96% |
| 40 small and 6 files of 0.5-12 MiB, 25.8 MiB | 0 | 252 ms (245-278) | 127 ms (124-132) | −50% |
| | 5 ms | 3.69 s (3.66-3.71) | 0.53 s (0.52-0.54) | −86% |
| | 40 ms | 20.6 s (20.6-20.7) | 3.1 s (3.1-3.1), 8.2 MiB/s from 1.2 | −85% |
| | 150 ms | 69.4 s (69.3-69.4) | 10.2 s (10.2-10.2) | −85% |

The first finished file comes no sooner, since it still takes its own round trips: within 6% either way from 5 ms up (at 40 ms 702, 1,074 and 701 ms before, 708, 1,095 and 659 after), and 7 to 16 ms later with nothing added, where 16 files share the server's queue. The 400 tiny files exceed the library's 100-file limit, so the benchmark runs that tree through `OfflineFolderDownload` directly with every other limit as shipped: the same transfers without the final move into the library.

**Browsing meanwhile.** A folder tap during a save at 40 ms took 92-95 ms after against 94-95 ms before, five taps per tree. Large files run alone with the same window as before, so a tap waits behind nothing it didn't before.

**Resources.** One channel per save instead of one per file. At most 16 files and 3.4 MiB of reads in flight; 3.4 MiB came from a 12 MiB file alone with its growing window; the trees of small files never went above 1.0 MiB, 16 files of one read each. The heap's peak above its start rose by 0.3 to 1 MB for the small trees, and stayed within 6 to 12 MB for the mixed one either way. Progress reports at 40 ms fell from 261 to 16 for 50 files, and from 2,025 to 83 for 400.

**Stopping a save**, 40 ms, after its first file. Cancellation returns within 5 ms either way. Before, its slot was free 3 to 4 ms later because a file cancelled while opening its channel closed the whole connection: every cancelled sample needed a new one afterwards, about nine round trips before browsing could continue. After, the slot is free 40 to 150 ms later, once the channel's close is answered, and the connection stays up in every sample. When the connection drops, both reconnect for the next operation; before, a drop that fell between two files could also be survived by the next file reconnecting, so a save sometimes finished. With 16 files in flight one is always mid-transfer, so the save fails, as a dropped read always did.

*Cost:* up to 16 open handles and a second server process per save; files committed in order, so a slow early file holds back the count shown; a dropped connection now always fails a save; the first file 7 to 16 ms later on a LAN; three small benchmark-only switches in `OfflineFolderDownload` and `SnapshotTransferBatch`. *Rejected:* a channel per file at several at a time (B), which beat sharing alone but lost to sharing with overlap and needs a channel per file; and a pool of channels, which nothing measured called for. *Would reverse it:* a server that mishandles several requests on one handle set at once, or limits open handles below 16; the batch then needs a smaller `concurrentFiles`.

## Offline folders: listing ahead while files run

8 November, the offline folders' listings from [the remaining opportunities](#remaining-opportunities). Before is the offline-folder change (#94) with the listing-wait measurement added (since removed; commit `44a44de` has it); after is this change. Both ran on the Mac mini against the loopback OpenSSH fixture through `latency_proxy.py`, alternating processes and reversing the order on the second pass, with taps, cancellation and interruption at 40 ms on both passes ([driver](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-offline-listing/paired.sh.txt)). No phone was used: these are proxy measurements on a Mac, not iPhone results.

**What limited it.** A save listed its folders one at a time, each only once every file found so far had started, and while it waited for a listing it could neither commit a finished file nor start another. The estimate by round trips was 7.5 s of the 25.5 s that 400 tiny files in 25 folders take at 150 ms; measured, the save waited 7.9 s for its listings. Removing the wait doesn't remove the time, though: files then set the pace.

**What changed.** Once a folder has been taken up, the save lists up to four of the folders queued after it, and takes each one up exactly where it would have listed it, with the same checks and limits, in the same order. Only queued folders are listed ahead, so the 16-level, 256-folder and 10,000-entry limits bound the listings too. A listing made ahead is used only if it succeeded; one that failed is listed again, alone, once every file before it has finished, so a failure among those files is reported first, as it would have been, and the error reported is the one a save listing one folder at a time reports. Listings ahead use the session's walk channel and never open a session: when the connection drops, the files in flight fail and the save says so at once, instead of waiting for an early listing to connect again. A transport that can't list that way (Demo, older adapters) lists one folder at a time, as before. They hold nothing of the save, so a save that ends cancels them without waiting.

**The candidates.** How far ahead, rotating in one process with listings on the browsing channel, two passes ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-offline-listing/sweep-listings-ahead-40-150ms.jsonl)):

| Listed ahead | 0 (before) | 2 | 4 | 8 |
|---|---:|---:|---:|---:|
| 400 tiny, 40 ms: total / waiting for listings | 7.37 s / 2.28 s | 6.58 s / 0.36 s | 6.54 s / 0.27 s | 6.46 s / 0.27 s |
| 400 tiny, 150 ms | 25.4 s / 7.88 s | 22.0 s / 1.24 s | 21.9 s / 0.94 s | 21.8 s / 0.96 s |
| 50 small, 40 ms | 1.43 s / 0.97 s | 1.35 s / 0.43 s | 1.38 s / 0.18 s | 1.38 s / 0.19 s |
| 50 small, 150 ms | 4.89 s / 3.43 s | 4.59 s / 1.55 s | 4.61 s / 0.64 s | 4.60 s / 0.63 s |
| Mixed, 40 / 150 ms | 3.05 s / 10.2 s | 2.98 s / 10.2 s | 3.00 s / 10.2 s | 2.99 s / 10.2 s |

Four takes nearly all the wait away for both trees and eight adds nothing. Which channel: the batch's own, which the opportunity suggested, was rejected without measuring, because a listing that timed out there would close the channel under every file in flight and report a file's failure instead of the listing's. On the browsing channel, two paired runs ([first](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-offline-listing/paired-browsing-channel.jsonl), [second](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-offline-listing/paired-browsing-channel-relist-fix.jsonl)) showed the gain but also a save interrupted by a dropped connection returning 1.1 to 1.2 s late in four of six `small50` samples, against 2 to 8 ms, with one baseline sample at 0.5 s: first because a failed early listing was listed again at once, which connected again, and then because a listing started ahead after the drop connected by itself. Listing again only once the files before it are done fixed the first, and listing ahead only over an open session the second.

### Results

Medians of four samples, two per process, ranges in brackets ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-offline-listing/paired-final.jsonl)).

| Save | Added | Before | After | Change |
|---|---:|---:|---:|---:|
| 400 tiny files, 25 folders | 0 | 509 ms (500-513) | 432 ms (430-442) | −15% |
| | 5 ms | 1.36 s (1.29-1.38) | 1.06 s (1.03-1.17) | −22% |
| | 40 ms | 7.71 s (7.66-7.74) | 6.81 s (6.69-6.92) | −12% |
| | 150 ms | 25.5 s (25.5-25.7) | 21.9 s (21.9-21.9) | −14% |
| 50 small files, 11 folders | 0 | 84 ms (82-95) | 78 ms (73-80) | −7% |
| | 5 ms | 245 ms (236-256) | 253 ms (236-269) | +3% |
| | 40 ms | 1.51 s (1.50-1.51) | 1.52 s (1.44-1.60) | +1%; 1.44 s with the walk channel open, 1.60 s opening it |
| | 150 ms | 4.95 s (4.91-4.96) | 4.91 s (4.64-5.15) | −1%; 4.66 s open, 5.14 s opening it |
| 40 small and 6 larger files, 5 folders | 40 ms | 3.12 s (3.09-3.15) | 3.21 s (3.10-3.32) | +3%; 3.12 s open, 3.29 s opening it |
| | 150 ms | 10.20 s | 10.23 s | 0% |

The save waited for its listings 0.95 s instead of 7.89 s for the 400 files at 150 ms, 0.35 s instead of 2.35 s at 40 ms. The first finished file came a quarter to a third sooner there (2.53 s against 3.79 s at 150 ms, 0.82 s against 1.14 s at 40 ms). On the first save of a session whose walk channel nothing had opened yet, which the benchmark has and the app rarely does (prefetch and searches open it when a folder opens), the listings ahead waited for it, three to four round trips, and the first file of the small trees came a fifth later or more. Every save stored the same 400, 50 and 46 files.

**Browsing meanwhile.** A folder tap during a save at 40 ms took 91 to 93 ms after against 92 to 95 ms before, ten taps per tree.

**Stopping a save.** Cancellation returned within 5 ms after and 8 ms before, and the slot was free within 160 ms either way. When the connection dropped, the save returned within 11 ms either way, but for one sample of 2.0 s for the 400 files; every sample needed one new connection afterwards, before and after.

**Resources.** Up to four listings in flight, from one. The 50 small files overlapped more, so their reads in flight rose from 0.66 to 1.08 MiB, within the 4 MiB pool, and the heap's peak above its start from 0.67 to 0.87 MB. Opening the walk channel, if nothing had, adds one channel to the session for as long as it lasts, as a search does.

*Cost:* up to four listings ahead on the walk channel, which a running search shares; listings ahead of a save that then fails are wasted and cancelled; with no walk channel open, the save opens it and its first file comes a few round trips later. *Rejected:* listing on the batch's channel, which would change the error a timed-out listing reports; listing ahead on the browsing channel, which after a dropped connection connected again by itself and delayed the save's failure by up to 1.2 s; eight ahead, which added nothing. *Would reverse it:* searches slowed by a save's listings on their channel, or a server that limits channels refusing the walk channel and the fallback queuing listings behind browsing.

### Checks for updates list further ahead, 30 December

Opening an offline folder's review checks it for updates: the same walk as a save, but it downloads nothing, so listings are its whole wait. It listed four folders ahead, as a save does. It now starts at four and lists one more ahead for each that comes back within two seconds, up to 16, backing off on slow or very large ones: the search's `ListingPacing`, unchanged. Folders are still taken up one at a time in the same order, with the same limits and errors, and one retry each. A save, and an update that downloads, still list four ahead.

It stays at four in three cases:
- **Browsing's own channel.** On a server that allows one channel, the check lists on the one browsing uses, and a tap waits behind every listing already sent. The service says so (`backgroundSharesBrowsing`), and the check asks after each listing.
- **Folders that may be huge.** No more than four are ahead at once of those whose own size on the server is 8,192 bytes or more, or is missing or zero.
- **After a dropped connection.** What was lost is listed again from four at once, widening as at the start.

**Before and after**, against `681650c`: MacBook Air (M3), Release, loopback OpenSSH through `latency_proxy.py`, a fresh process per sample, versions taking turns, medians of three. They include opening the walk channel, about three round trips.

| Folders | 40 ms | 150 ms |
|---|---:|---:|
| 25 | 894 → 525 ms | 2,961 → 1,723 ms |
| 100 | 2,553 → 977 ms | 8,579 → **3,286 ms** |

An offline folder holds at most 100 files, so 25 folders is nearer ordinary use than 100.

**Why 16.** Up to 32 took 2,705 ms for 100 folders at 150 ms and the same as 16 for 25. But the first tap on a slow one-channel server waited longer (below), and more listings at once are more to lose with the connection.

**Browsing meanwhile.** With one channel the check is no faster: up to 32 ahead, 100 folders at 150 ms took 8,277 ms before and 8,227 ms after. If the check starts before anything has been opened, though, the server hasn't refused a second channel yet, so the first folder tap waits for listings already sent. One channel, 100 ms per folder, 40 ms away, median (range), measured before the restart after a drop was changed, which does nothing until a connection drops:

| First folder tap | Before | Up to 16 | Up to 32 |
|---|---:|---:|---:|
| 100 folders, 1.5 to 4 s in, 15 taps each | 1,364 ms (992–1,598) | 1,721 ms (1,031–2,479) | 2,437 ms (1,056–4,418) |
| 25 folders, 1.5 s in, 3 taps each | 1,052 ms (990–1,081) | 1,944 ms (1,944–1,986) | 1,923 ms (1,232–1,930) |

Later taps were unchanged.

**Folder sizes.** A server that sends none, or zero as rclone does, gets no gain: 100 folders at 150 ms took 8,624 ms before and 8,630 ms after. In exchange, huge folders found after many small ones no longer raise the peak: 32 folders of 20,000 files after 30 small ones peaked at 30 MiB before and after, against 77 MiB without the limit, and the 10,000-entry error came as soon as before. APFS reaches 8,192 bytes at 254 entries (measured). By calculation from Linux 6.12, ext4 passes it at about 204 entries with names of 12 characters, 146 with 20, 102 with 32 and 85 with 40, and never shrinks a folder again. If every folder passes it the gain is gone. ZFS gives the number of entries as the size, so there it catches only folders of about 8,190 entries or more; a limit of 65,536 missed 40 folders of 10,000 and peaked at 67 to 74 MiB instead of 16.

**Dropped connections.** One drop, time from the drop, medians of two or three at each point of the drop: 100 folders 8.5–9.2 → 3.3–3.9 s at 150 ms and 2.6–2.8 → 1.0–1.1 s at 40 ms; 25 folders 3.0–3.6 → 2.0–2.3 s and 1.0–1.1 → 0.6–0.7 s. A second drop while the lost folders are being listed again ends the check, as before. At 150 ms, five attempts per round trip, the last that did came 2.25 s after the first drop in both versions for 100 folders, and 2.25 s before and 1.95 s after for 25. A server that came back listing one folder at a time, at 500, 800 or 1,000 ms each, finished in all nine checks per version, and sooner: 48–52 → 32–33 s at 1,000 ms for 60 folders.

*Cost:* the late first tap and the servers with no gain above. *Rejected:* widening on the chosen folder's own answer, or jumping straight to the most: where later folders took 1 s each, too many queued at once, the deadline closed the channel and the check failed where four ahead finishes. Listing what a drop took again as wide as before it, which cut the time a second drop can end the check to 1.65 s, but timed out at 1,000 ms per folder where four finishes. Counting names as they arrive, which needed changes in the transport. A second retry. *Would reverse it:* a server that limits open handles below 16, or one where checks start to time out.

**The same for updates, not adopted.** With 32 ahead fixed, on the old code, Update Changed Files with nothing changed went from 8,076 to 1,591 ms for 100 folders at 150 ms, and a full Update from 8,410 to 5,859 ms. It needs its own look at listings competing with files.

*Not measured:* this version on a physical iPhone or iPad, real Wi-Fi or mobile data, servers other than OpenSSH, and a real ZFS or rclone server; the folder sizes those give were substituted in the test build.

## Live content searches: listing ahead while reading

8 November, the first item of the remaining opportunities as they stood. Before is the offline-folder change (#94) with the new measurements added, the only commit both builds share; after is this change. Both ran on the Mac mini against the loopback OpenSSH fixture through `latency_proxy.py`, alternating processes and reversing the order on the second pass ([driver](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-search/paired.sh.txt), [summary](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-search/pair.py.txt)). No phone was used: these are proxy measurements on a Mac, not iPhone results.

**What limited it.** The walk took finished listings one at a time from its task group and offered the read-ahead only the files of folders it had taken. While it read a folder's files it took no listings, so folders listed meanwhile waited unseen, and reads went about a folder at a time: at 40 ms the read-ahead never held more than 10 to 24 of its 32 files, and 500 files took 22.9 s where an index of them takes 3.7 s. The fixture's `tree` holds empty files, so it can't show a first match; `pipeline` now also searches `texts`, the same 364 folders with 1 to 6 KB of text in each file, about one in six from the third level down holding "kestrel", and records time to the first match, what was examined, and the most each search had in flight.

**What changed.** Listings post their results to the walk, which takes them without waiting, accepts every folder now next in queue order (its subfolders join the queue and its files are offered to the read-ahead, in the walk's order), and starts more listings. A live contents search does this before each file, and while it waits for a file's read it wakes for any listing or read that finishes, so a later folder's files start reading while an earlier one's are still out. It sends reads before new listings when both are ready, since the first match waits for reads. It lists at most 32 folders ahead of the folder it is reporting. Folders are still reported strictly in queue order, after their files have been read, and every read is still charged to the limits as it starts. Name searches and index builds keep their order exactly: a walk that isn't a live contents search starts listings only after reporting, so a limit reached in a folder starts nothing after it.

**The candidates**, in one process, two passes each ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-search/lookahead-sweep.jsonl)). How far to list ahead:

| Folders listed ahead | 4 | 8 | 16 | 32 | 64 | 128 |
|---|---:|---:|---:|---:|---:|---:|
| `tree`, 5 ms | 1.59 s | 1.00 s | 0.67 s | 0.70 s | 0.68 s | 0.70 s |
| `tree`, 40 ms | 10.8 s | 6.16 s | 3.62 s | 3.49 s | 3.59 s | 3.66 s |
| `tree`, 150 ms | 30.1 s, stopped | 21.5 s | 12.8 s | **12.2 s** | 12.3 s | 12.4 s |
| `texts` "kestrel", 40 ms, first match / total | 650 ms / 6.31 s | 642 ms / 3.71 s | 658 ms / 3.27 s | 672 ms / 3.29 s | 684 ms / 3.32 s | 679 ms / 3.41 s |
| `texts` "kestrel", 150 ms, first match / total | 2.20 s / 22.2 s | 2.21 s / 13.4 s | 2.23 s / 11.6 s | 2.25 s / 11.6 s | 2.26 s / 11.7 s | 2.25 s / 11.7 s |

Thirty-two is within 5% of the best in every row and the fastest for `tree` at 150 ms, and it matches the read-ahead's 32 files, so even a tree with one readable file per folder can fill it. Then whether to take listings only between files (A) or also while waiting for a read, sending reads first (B), at 32, alternating within one process, three samples each ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-search/arms-ab.jsonl); recorded with a switch since removed):

| | A, between files | B, also while waiting (shipped) |
|---|---:|---:|
| `tree`, 0 / 5 / 40 / 150 ms | 275 ms / 712 ms / 3.56 s / 12.3 s | 326 ms / 622 ms / 3.27 s / 11.5 s |
| "kestrel" first match, 0 / 5 / 40 / 150 ms | 72 ms / 137 ms / 687 ms / 2.24 s | 69 ms / 111 ms / 459 ms / 1.57 s |
| "kestrel" total, 40 / 150 ms | 3.30 s / 11.6 s | 3.26 s / 11.2 s |

B brings the first match a fifth to a third sooner from 5 ms up and is a little faster overall; with nothing added it wakes more often and `tree` took 50 ms longer, still a third less than before.

### Results

Medians of four samples, two per process; ranges in brackets ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-search/paired-0-5-40-150.jsonl)). A search stops at 500 files or 30 seconds.

| Search | Added | Before | After | Change |
|---|---:|---:|---:|---:|
| `tree`, 500 empty files, nothing matches | 0 | 442 ms (349-596) | 290 ms (240-342) | −34% |
| | 5 ms | 3.94 s (3.73-4.04) | 0.64 s (0.58-0.66) | −84% |
| | 40 ms | 22.9 s (22.9-23.2) | 3.36 s (3.27-3.48) | −85% |
| | 150 ms | 30.2 s, stopped at 217 to 240 files | 11.8 s (11.5-12.0), all 500 | −61%, and finished |
| `texts`, "kestrel", first match | 0 | 47 ms (44-51) | 54 ms (45-67) | +13% |
| | 5 ms | 212 ms (195-222) | 116 ms (109-129) | −45% |
| | 40 ms | 1.03 s (0.97-1.14) | 0.47 s (0.46-0.47) | −55% |
| | 150 ms | 3.32 s (2.86-4.44) | 1.58 s (1.58-1.59) | −52% |
| `texts`, "kestrel", all 79 matches | 0 | 531 ms (524-543) | 258 ms (248-272) | −51% |
| | 5 ms | 2.35 s (2.23-2.59) | 0.54 s (0.53-0.55) | −77% |
| | 40 ms | 11.2 s (10.4-12.8) | 3.23 s (3.20-3.24) | −71% |
| | 150 ms | 30.4 s, stopped at 51 to 70 matches | 11.5 s (11.2-11.6), all 79 | −62%, and finished |
| `texts`, nothing matches | 40 ms | 12.4 s (11.7-12.7) | 3.23 s (3.22-3.27) | −74% |
| | 150 ms | 30.6 s, stopped at 354 to 396 files | 11.3 s (11.2-11.6), all 500 | −63%, and finished |

A live search now takes about as long as an index build of the same files (3.67 s at 40 ms, 12.7 s at 150 ms). Index builds didn't change: 3.69 s against 3.67 s at 40 ms, 12.67 s against 12.65 s at 150 ms; at 5 ms two outliers in the first run were noise, ten samples each giving 588 ms before and 589 ms after ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-search/index-recheck-5ms.jsonl)). With nothing added the first match came 6 ms later, within the spread; reads and listings then compete for one server process, and the walk wakes for each. Wherever both finished, the folders reported (144 and 84), files read (500), bytes read (1,680 KB) and matches (79) were identical.

**Browsing meanwhile.** A folder tap during each search at 40 ms took 87-90 ms after against 90-95 ms before, five taps each, and 84-85 ms against 93-95 ms just after cancelling one. The search's listings and reads stay on its own channel.

**Resources.** At most 32 reads in flight, the read-ahead's window, which before was rarely reached (10 to 24); their reservations peaked at 2.0 to 2.1 MiB, against 0.6 to 1.6, within the read-ahead's existing bounds of 32 files and 2 MiB of listed bytes (reservations add each file's 64 KB growth allowance). Listings in flight fell from 64 to 21, and folders listed ahead of the one reported from 65 to 32. The counters behind these peaks have since been removed; commit `44a44de` has them. The heap's peak above its start was 1.8 to 2.0 MB against 1.6 to 2.0 MB.

**Stopping a search.** Cancelling one half a second in ends its stream within 0.2 ms either way, and a folder tap straight afterwards takes one listing's time on the same connection.

*Cost:* reads and listings compete on the search's channel, so on a slow server listings may wait longer behind reads (`ListingPacing` halves the listings at once when they take over 5 s); when the match limit stops a search early, up to 32 folders' listings and 32 reads may already be under way, and those reads stay charged; with nothing added, the first match comes a few milliseconds later and the walk wakes for every finished read. *Rejected:* listing ahead by 4 or 8 folders, which left most of the gain, and by 64 or more, which only delayed the first match; taking listings only between files (A), which delayed the first match by a third. *Would reverse it:* listings timing out on a slow server that the previous walk listed in time.

## Read-window pacing on the phone at 150 ms: keep `TransferPacing`

8 November, on the physical iPhone 17 Pro (iOS 27.2, Release with testability, a separate bundle ID, uninstalled afterwards) against a throwaway OpenSSH fixture on the Mac mini's loopback. The mini is on gigabit Ethernet; the phone reached it over the home Wi-Fi through an `nc` relay on the mini's LAN address, because Little Snitch lets `nc` take LAN connections but not the fixture, and `latency_proxy.py` on loopback added the delay ([runner](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-phone-window/phone_run.py.txt)). The arms rotate within one process: fixed at 16, growing to 64 (shipped), fixed at 64 and, in `windowtaps`, growing to 128, each a 64 MiB download with five folder taps during it.

**The path first.** With nothing added, the first attempt read only 8.8 to 9.8 MiB/s, with the phone further from the Wi-Fi. Moved closer, it read 68 to 80 MiB/s ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-phone-window/relay-only.jsonl)), so at 150 ms nothing below the window limits a download. A fixed 64 can carry about 26 MiB/s there.

| iPhone ← mini, 150 ms added | Fixed 16 | Growing to 64 (shipped) | Fixed 64 | Growing to 128 |
|---|---:|---:|---:|---:|
| Free link, `windowpairs`, 9 each | 5.29 MiB/s (5.27-5.33) | 13.2 MiB/s (13.0-13.5) | 15.2 MiB/s (14.4-15.6) | |
| Free link, `windowtaps`, 9 each | 5.29 MiB/s | 13.3 MiB/s (12.9-13.5) | 15.4 MiB/s (14.6-15.6) | 13.9 MiB/s (13.2-14.2), grew to 99-122 |
| A folder tap meanwhile, 45 each | 339 ms (327-353) | 336 ms (328-409) | 338 ms (325-464) | 339 ms (328-429) |
| Capped at 100 Mbit/s, 4 each | 5.24 MiB/s | 8.99 MiB/s, grew to 48-63 | 9.34 MiB/s | 9.00 MiB/s |
| A folder tap meanwhile, 20 each | 339 ms (325-372) | 400 ms (334-577) | 674 ms (334-739) | 379 ms (328-515) |

([free link](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-phone-window/phone-150ms.jsonl), [capped](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-phone-window/phone-150ms-100mbit.jsonl).) On the free link a fixed 64 is 15% faster and taps don't notice, since nothing queues. The growing window does reach 64, but it holds 57 reads in flight on average against 62: what it loses is the climb from 16 at the start of every transfer, which on a 64 MiB file at 150 ms is about four round trips. A limit of 128 doesn't help, for the same reason. On a full link a fixed 64 gains 4% and makes taps wait 1.7 times as long, as on the Mac. The first, weak-signal pass said the same in one sample: fixed 64 at 6.7 MiB/s with taps at 979 ms, growing at 5.9 MiB/s with taps at 411 ms ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-08-phone-window/phone-150ms-weak-wifi-smoke.jsonl)).

**Decision.** Nothing changed. The phone shows a real gain for a fixed 64 only where the link has room to spare, and the same setting costs browsing wherever the link is full. Which of the two a person is on can't be known before the transfer starts, and the growing window keeps taps fast on both. *Would reverse it:* a rule that starts nearer 64 where the link has room, without queueing more where it is full; carrying the last settled window between transfers on one connection was the candidate, since [adopted for the download queue only](#starting-at-the-last-transfers-window-in-the-download-queue).

## An audit of what was left: 11 November

Four read-only audits of the transport, storage, search and interface code, each finding checked against the code before anything changed. Only link resolution was timed against a baseline, on a MacBook Air (M3, 16 GB, macOS 27.2.1) against the loopback OpenSSH fixture through `latency_proxy.py`; no phone was used. What scrolling avoids is counted by a test, and no time is claimed for it.

**Following a link: half the round trips.** Tapping a link row, checking a media file before previewing it and starting an export each asked for the canonical path and then, one round trip later, for what was there. They now go together. A link inside a document took four requests in turn: the starting folder, the document, the target, and what the target is. The first two now go together, and so do the last two. Every answer is judged in the order it was before, the boundary first. Five runs a line, in the order after, before, before, after ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-11/resolve-40-150ms.txt)):

| Mac → fixture through the proxy | Added | Before | After |
|---|---:|---:|---:|
| A link row, or a file about to be previewed or exported | 40 ms | 88 and 100 ms | 43 and 45 ms |
| | 150 ms | 308 and 311 ms | 155 and 156 ms |
| A link in a document | 40 ms | 175 and 177 ms | 90 ms, and 168 ms on the first pass, whose fastest run was 103 ms |
| | 150 ms | 617 and 621 ms | 310 and 310 ms |

*Cost:* what a link leads to is now described from the path as asked for, not from its canonical form. Both follow links from the same place, so they describe the same file unless it is replaced between the two requests, which could already happen over the longer wait. Reading the file still checks the boundary again on the handle it opens.

**Scrolling a rendered document: its content was built again on every frame.** The scroll offset is saved as a document scrolls. It was an observed property that the rendered view read as it was made, so each frame's write had the whole document's content built again, every paragraph of it. A hosted test that scrolls a 300-section document in 40 steps counted 40 builds before and none after (iPhone 18 Pro simulator, iOS 27.2). The two offsets are no longer observed; nothing on screen shows them, and views take them when they appear and when they restore a position. No frame times were measured, on the simulator or a phone, so how much smoother a long document scrolls isn't claimed.

**Left alone.**

- *Starting a transfer at the window the last one settled at* (the third of the remaining opportunities). Read from the code, it needs a floor apart from the starting window, the window as it was when the last new range was issued and not its final value, and no shrinking until a first full window is answered; that last is what also queues more behind a link that has since filled. A server's TCP slow start after idle may take much of the gain away. It was then [measured on the phone, and later adopted for the download queue](#starting-at-the-last-transfers-window-in-the-download-queue).
- *The `CLOSE` of a transfer on a channel of its own*, one round trip in about ten for a small image, since closing the channel releases the handle. It would stop a failed `CLOSE` failing a complete download, which is a change in what is reported for a small gain.
- *Sorting only what a walk reports.* A name search sorts every name in each folder, though only folders and matches need an order. By estimate, not measurement, that is about 4% of a search of the benchmark's 1,000 folders; it would matter for trees of very large folders, and the walk's order is covered by tests that would all have to move with it.
- *The rich renderer's second parse.* Choosing the renderer parses a Markdown document again after its index did. It is off the main actor and small for ordinary documents.

## Starting at the last transfer's window, in the download queue

11 November. A transfer starts its read window at 16 and climbs, which left the phone at 87% of a fixed 64 at 150 ms on a free link. The candidate starts a transfer at the window the last one on the same connection had when it issued its last new range with a full window outstanding; a file's tail always shrinks the window, so its final value is no use.

Through the proxy it worked: on the physical iPhone 17 Pro, 15.5 against 13.7 MiB/s on a free link, as fast as a fixed 64, with folder taps unchanged. But the proxy adds its delay above TCP, so the server's TCP sees only the LAN. Against OpenSSH 9.6 in a container on a Linux host, with `tc netem delay 150ms` on its interface, the delay is on the packets. Each figure is the second of two 64 MiB downloads on one connection, median and range ([raw](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-11-window-carry/phone-linux-packet-delay-150ms.jsonl), [container](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-11-window-carry/linux-server.Dockerfile.txt)); "slow start" is `net.ipv4.tcp_slow_start_after_idle`, on by default.

| iPhone ← Linux, 150 ms on the packets | Growing (shipped) | Carry | Fixed 64 |
|---|---:|---:|---:|
| No pause, slow start on, 6 each | 11.5 MiB/s (11.3-11.7) | 12.3 MiB/s (12.3-12.7) | 12.3 MiB/s (11.7-12.7) |
| 5 s pause, on, 6 each | 10.3 MiB/s (10.1-10.5) | 10.0 MiB/s (9.9-10.2) | 10.6 MiB/s (10.3-11.0) |
| Its worst folder tap | 968 ms (963-987) | 1,262 ms (1,141-1,308) | 1,263 ms (1,133-1,314) |
| 5 s pause, off, 6 each | 11.6 MiB/s (11.2-11.7) | 12.4 MiB/s (12.4-12.8) | 12.4 MiB/s (12.4-12.8) |
| Its worst folder tap | 410 ms (396-424) | 399 ms (396-419) | 404 ms (387-474) |
| No pause, off, send buffer limit 32 MiB, 4 each | 13.4 MiB/s (12.8-13.6) | 15.6 MiB/s (14.7-16.0) | 15.5 MiB/s (15.1-16.0) |

Two things in the server's TCP take the gain away.

- *Its send buffer.* Linux's default limit of 4 MiB (`tcp_wmem`) holds a window of 64 to 12.4 MiB/s at 150 ms, where 32 MiB allows 15.5. So against a server with defaults a fixed 64 is 7% ahead of growing, not the 15% the proxy showed.
- *A pause.* With slow start after idle on, the server's congestion window begins again. After 5 s the second transfer took about 0.7 s longer to its first MiB whatever the arm, and a tap's reply waits behind 64 reads' replies and not 16.

**Decision, 11 November.** Not adopted: most servers are Linux with these defaults, and a person's exports and previews are seconds or minutes apart. There the carry gains nothing and the worst tap takes 0.3 s longer. What would reverse it was transfers following one another without a pause on one connection, with a 10% gain there.

**Queued downloads, 27 December.** That is now how [the download queue](#adjacent-downloads-11-december) works, and its connection carries no browsing for a tap to wait on. These are the times for each file after the first, from the one before it finishing to its own finish. The server was OpenSSH on Ubuntu 24.04 with default TCP settings and the delay on its packets (`tc netem`). Queues held five files of 8 or 16 MiB, or three of 32 MiB, on one connection. Medians; the arms took turns.

| Size, added delay | Starting at 16 | At the last window | Fixed 64 |
|---|---:|---:|---:|
| Mac, 8 MiB, 150 ms | 1.65 s | 1.29 s (21% less) | 1.29 s |
| Mac, 16 MiB, 150 ms | 2.16 s | 1.77 s (18% less) | 1.76 s |
| Mac, 32 MiB, 150 ms | 3.10 s | 2.78 s (10% less) | 2.75 s |
| Mac, 8 MiB, 40 ms | 0.64 s | 0.53 s (18% less) | 0.57 s |
| Mac, 16 MiB, 40 ms | 0.75 s | 0.63 s (15% less) | 0.61 s |
| Mac, 32 MiB, 40 ms | 1.04 s | 0.86 s (17% less) | 0.84 s |
| iPhone, 8 MiB, 150 ms | 1.97 s | 1.63 s (17% less) | |
| iPhone, 16 MiB, 150 ms | 2.60 s | 2.15 s (17% less) | |
| iPhone, 32 MiB, 150 ms | 3.97 s | 3.51 s (11% less) | |
| iPhone, 8 MiB, 40 ms | 0.83 s | 0.73 s (12% less) | |
| iPhone, 16 MiB, 40 ms | 1.15 s | 1.09 s (5% less) | |
| iPhone, 32 MiB, 40 ms | 1.77 s | 1.82 s (3% more, within the spread) | |

The Mac ran five rounds at 150 ms and six at 40 ms; the iPhone 17 Pro (iOS 27.3.1, Release) ran four of each over Wi-Fi, on a link that carried 15 to 20 MiB/s with nothing added. The first file gains nothing. At 150 ms it took anywhere from 4 to 25 s while the server's TCP opened up, so totals for whole queues don't compare.

**Adopted, for the download queue only.** The window lasts only as long as the queue's connection: a new one starts at 16 again, and so does each file whose channel is borrowed from browsing. From the carried window a transfer still shrinks as far as 16 if the link has slowed. Previews, Save Original, offline folders, uploads and copies start as before.

`--only queue` times it, on a server with files named `q8-0.bin` to `q8-4.bin`, `q16-0.bin` to `q16-4.bin` and `q32-0.bin` to `q32-2.bin` in its root, of 8, 16 and 32 MiB. Compare with the revision before this one, with the scenario added.

## Remaining opportunities

Theoretical until measured, most promising first.

1. **Repeated server searches of one folder.** About six of nine round trips prove the root, 240 ms at 40 ms. Keeping a verified root would hold a directory descriptor and a server process open between searches, and then trust them later: the folder can be renamed, replaced or unmounted meanwhile and the descriptor still names the old one, so every search would have to prove the path against it again, which costs most of what it saves. Proving it only by `REALPATH` and `stat` over SFTP, two of the nine, is the variant worth measuring, on a Linux guest, with a test that replaces the folder between searches.
2. **The first requests with `INIT`.** One round trip per channel, measured on seven implementations; see [why it was left out](#connection-setup-nothing-to-adopt).
3. **A transfer's own `CLOSE`, a walk's sorting and the rich renderer's second parse.** Each is described, with why it was left, under [the audit of 11 November](#an-audit-of-what-was-left-11-november).

## Files landing in a folder on screen, 29 December

A folder on screen lists itself again when an upload or copy lands in it. Each arrival used to cancel the listing the one before had started, so where a folder took longer to list than a file took to send, nothing showed until the batch was over. An arrival now waits for the listing under way and shares one more; `FolderView.keepListed` has the rules. Files landing within a tenth of a second of each other share a listing, for at most half a second.

Twenty uploads of 20 kB in the hosted folder screen, with the app's own connections to loopback OpenSSH through a delaying relay. MacBook Air (M3), iOS 27.3 simulator, Release, medians of six runs per build, interleaved with `681650c`:

| Entries, added delay | First upload visible | Last visible after it landed | Rows replaced | Listing data |
|---|---:|---:|---:|---:|
| 100, none | 305 → 480 ms | 19 → 224 ms | 1 → 1 | 338 → 42 KiB |
| 2,000, none | 480 → 618 ms | 186 → 364 ms | 1 → 1 | 846 → 299 KiB |
| 10,000, none | 1,025 → 1,180 ms | 725 → 920 ms | 1 → 1 | 1,930 → 1,382 KiB |
| 100, 40 ms | 965 → 1,064 ms | 154 → 254 ms | 20 → 19 | 335 → 338 KiB |
| 2,000, 40 ms | 6,287 → **1,257 ms** | 364 → 297 ms (216 to 511 over two sets) | 1 → 11 | 4,331 → 3,302 KiB |
| 10,000, 40 ms | 6,917 → **1,960 ms** | 1,046 → 668 ms | 1 → 5 | 6,805 → 7,238 KiB |
| 100, 150 ms | 2,948 → 3,018 ms | 378 → 480 ms | 20 → 19 | 335 → 339 KiB |
| 2,000, 150 ms | 3,995 → 3,622 ms | 962 → 179 ms | 10 → 16 | 4,926 → 4,772 KiB |
| 10,000, 150 ms | 22,894 → **5,584 ms** | 2,939 → 796 ms | 1 → 6 | 7,536 → 8,268 KiB |

Without the tenth of a second, the same batch into 100 entries with no delay replaced the rows 13 times and took 1.7 s where it had taken 0.5 s, on a busy machine: replacing rows takes the main thread, which the transfers need too.

*Cost:* up to a fifth of a second before a file shows, and up to one more listing for the last. Large folders replace their rows several times in a batch where they did once, each time holding the main thread for about 70 ms here. Scrolling 10,000 rows meanwhile, the longest frame went from 83 to 92 ms and missed frames from 1% to 2%. With the app held to background priority, as a proxy for an older device, 2,000 rows at rest took 4.0 s of main thread over a batch where they took 2.5 s, with 18% of frames missed instead of 5%, and the batch took 10.5 s instead of 9.3 s.

With VoiceOver or Switch Control on, nothing changes: each arrival still cancels the listing. A trial without that exception made VoiceOver land and speak again 7 times during a batch, where once is usual, and on another file each time if files landed above.

**On an iPad.** iPad Pro (M5), iOS 27.3.1, signed Release builds, medians of five processes per build, the one that goes first alternating. `testFolderScreenWhileFilesArrive` ran over its stand-in server, which takes as long as OpenSSH 40 ms away did: 280 ms a file, 270 ms to list 2,000 names and 1 s to list 10,000.

| Entries, still | First upload visible | Last visible after it landed | Longest frame | Main thread busy |
|---|---:|---:|---:|---:|
| 100 | 520 → 615 ms | 136 → 252 ms | 38.6 → 38.8 ms | 1,628 → 1,341 ms |
| 2,000 | 689 → 791 ms | 320 → 543 ms | 41.5 → 36.7 ms | 1,558 → 1,254 ms |
| 10,000 | 7,332 → **1,527 ms** | 1,059 → 1,387 ms | 49.2 → 51.2 ms | 865 → 949 ms |

At 2,000 the stand-in lists just faster than files land, so the old code kept up and there was nothing to win. One pair at 3,000 went from 6,675 to 871 ms. Scrolling gave the same picture.

*Not measured:* an older device, an iPhone, and a server other than OpenSSH. The tables were taken before the exception for VoiceOver was added; a repeat after it, three runs per build at 40 ms, gave 6,287 → 1,264 ms at 2,000 and 6,908 → 1,954 ms at 10,000.

## Adjacent downloads, 11 December

A successful foreground download can pass its session to the next queued file on the same transport and connection profile. Each file still gets its own path, version, storage and resume checks. An empty queue, a different transport or route, a failure or cancellation ends reuse. There is no idle timer holding the session open.

Two paired runs per condition on a Mac using the loopback OpenSSH fixture and the Swift debug build. Each run queued 20 distinct files of 8,192 to 8,211 bytes and verified each result byte for byte. Alternating two transports for the same profile forced the queue to reconnect for every file. Both runs with a single transport used one SSH connection. The second pair reversed the order. A separate warm browsing connection listed the same folder repeatedly during each queue.

| Added round-trip delay | Reconnect, queue time | Reuse, queue time | Reconnect, listing p95 | Reuse, listing p95 |
|---|---:|---:|---:|---:|
| 40 ms | 11.93–12.55 s | 8.39–8.49 s | 104–116 ms | 102–103 ms |
| 150 ms | 41.08–41.22 s | 29.01–29.24 s | 327–332 ms | 326–331 ms |
| 40 ms, 0.5 Mbit/s | 16.92–17.04 s | 12.07–12.11 s | 158–160 ms | 157–161 ms |

Each range covers the two runs. The listing percentiles use 80–129 complete listings per run. They exclude touches, layout and rendering. The proxy adds a fixed delay, without packet loss or jitter. Only the last row caps bandwidth, independently in each direction on each connection. The sample is too small to infer a change in browsing latency. These measurements describe small files on this fixture. They do not predict a phone's frame times or sustained throughput.

To reproduce, run the following at the repository root.

```sh
REMOTEFILES_BENCHMARK_DOWNLOADS=1 scripts/benchmark-latency.sh 40 0 2
REMOTEFILES_BENCHMARK_DOWNLOADS=1 scripts/benchmark-latency.sh 150 0 2
REMOTEFILES_BENCHMARK_DOWNLOADS=1 scripts/benchmark-latency.sh 40 0.5 2
```

## Small downloads side by side, 30 December

With the connection reused, a small file still cost the queue about six round trips of its own: resolving its folder and path, opening it, checking it, reading it and closing it. So the time to download a selection grew with the number of files and the distance to the server, not with their size. New files of known size now run up to 16 at a time on the queue's one SFTP channel, as an [offline folder's](#offline-folders-one-channel-sixteen-files-at-a-time) do, but with at most 192 KiB between them by their listed sizes. [What that means for order, storage, stopping and failures](DOWNLOADS.md#small-files-side-by-side).

The shipped `DownloadManager` and SFTP transport, in Release, on a MacBook Air (M3, macOS 27.3) against loopback OpenSSH through the delaying proxy. The two builds took turns, each sample in a process of its own from a cold connection, as the app's queue starts. Time from choosing the files to the last one completed; medians and ranges, 5 to 7 samples; every file's bytes were checked in every sample.

| Files | Added delay | One at a time | Side by side |
|---|---:|---:|---:|
| 1 of 8 KB | 40 ms | 589 ms (579-600) | 584 ms (580-635) |
| 4 of 8 KB | 40 ms | 1,337 ms (1,331-1,338) | 602 ms (594-613) |
| 12 of 8 KB | 40 ms | 3,344 ms (3,322-3,360) | 625 ms (616-630) |
| 100 of 8 KB | 40 ms | 25.3 s (25.1-25.4) | 2.22 s (2.11-2.28) |
| 100 of 16 KB | 40 ms | 25.2 s (25.1-25.2) | 2.74 s (2.60-2.75) |
| 40 of 60 KB | 40 ms | 10.4 s (9.7-10.5) | 3.90 s (3.85-3.96) |
| 12 of 1 MB | 40 ms | 3,875 ms (3,724-3,888) | 3,877 ms (3,851-3,922) |
| 64 MiB alone | 40 ms | 1,507 ms (1,474-1,516) | 1,512 ms (1,467-1,526) |
| 64 MiB, then 20 of 8 KB | 40 ms | 6,530 ms (6,479-6,710) | 2,056 ms (2,019-2,063) |
| 1 of 8 KB | 150 ms | 1,910 ms (1,904-1,913) | 1,910 ms (1,907-1,917) |
| 12 of 8 KB | 150 ms | 10.7 s (10.6-10.7) | 1.93 s (1.91-1.95) |
| 100 of 8 KB | 150 ms | 82.1 s (81.7-82.2) | 7.01 s (6.90-7.09) |
| 64 MiB, then 20 of 8 KB | 150 ms | 21.0 s (21.0-21.0) | 6.56 s (6.55-6.57) |
| 100 of 8 KB | none | 1,096 ms (1,095-1,124) | 506 ms (500-532) |
| 64 MiB alone | none | 133 ms (122-186) | 135 ms (127-186) |
| 12 of 8 KB, 4 Mbit/s | 40 ms | 3,585 ms (3,571-3,810) | 822 ms (807-872) |
| 100 of 8 KB, 4 Mbit/s | 40 ms | 26.8 s (26.5-27.0) | 3.39 s (3.22-3.46) |
| 100 of 8 KB, dropped after 30, with **Retry** | 40 ms | 25.3 s (24.9-25.7) | 3.44 s (3.41-3.50) |
| 100 of 8 KB, dropped after 30, with **Retry** | 150 ms | 83.8 s (83.6-84.1) | 11.2 s (8.3-11.3) |
| 12 of 8 KB, background priority | 40 ms | 3,649 ms (3,594-3,718) | 731 ms (729-793) |

The last row stands in for an older device and is only a proxy for one. The queues of 100, those of 40 and those at 150 ms ran beside others, since they mostly wait. The rows of 8 KB, 1 MB and 64 MiB were taken with the limit at 256 KiB, which makes no difference to them: sixteen files of 8 KB come to 128 KiB, and the larger ones run alone under either.

**Why no more than 192 KiB.** Browsing has a connection of its own but the same link, and a folder tap waits behind whatever the downloads have asked for. One proxy gave every connection a single 20 Mbit/s queue, 40 ms away and deep enough (4 MiB) never to push back, while folders of 100 entries were opened one after another. One build with the limit as a setting, the arms rotating; slowest twentieth of the taps, median of 5 runs (10 for the 12 files):

| Files | One at a time | 128 KiB | 192 KiB | 256 KiB | 512 KiB | 1 MiB |
|---|---:|---:|---:|---:|---:|---:|
| 12 of 8 KB | 113 ms | | | 115 ms | 114 ms | 113 ms |
| 100 of 8 KB | 122 ms | | | 133 ms | 142 ms | 136 ms |
| 100 of 16 KB | 120 ms | 132 ms | **158 ms** | 205 ms | | |
| 40 of 60 KB | 123 ms | 134 ms | **133 ms** | 160 ms | 262 ms | 436 ms |
| 40 of 200 KB | 179 ms | | | 179 ms | 221 ms | 539 ms |

Blanks weren't measured; 8 KB files never reach 192 KiB, and 200 KB ones run alone at it. The median tap stayed between 106 and 120 ms in every arm. So 192 KiB is the largest limit tried that kept the slowest taps within half as long again in every case, and it gives up only what files of tens of kilobytes would have gained: 40 of 60 KB took 4.2 s on that link, against 11.2 one at a time, 3.4 with 256 KiB and 2.1 with 1 MiB. Two files over 96 KiB each never run together, so a selection of those gains nothing. For comparison, 1 MB files one at a time already make the slowest taps 501 ms there. (The 60 KB row is from two runs; one at a time gave 121 and 123 ms, and 256 KiB 163 and 160.)

- **The first file comes a little later**, because it shares the channel from the start. On that link, 747 ms instead of 698 for 100 of 8 KB, 768 instead of 701 for 100 of 16 KB, 706 instead of 672 for 40 of 60 KB. At 4 Mbit/s, 887 instead of 665 for 100 of 8 KB.
- **Saves of the list** fell from 401 to 385 for 100 files of 8 KB, and from 49 to 37 for 12: starting several files is one save. Finishing them together (below) later brought 100 to about 260 at 40 ms, and 12 to 27.
- **Peak memory** of the test process rose by about 2 MiB when files overlapped (100 of 8 KB: 6.6 to 8.4). For 64 MiB alone at 40 ms it was also a little higher, 9.9 MiB against 8.7 (medians of 20, ranges 7.6 to 15.2 and 7.3 to 13.9), and no different with no delay. No cause was found.
- **A dropped connection** left at most one file needing **Retry**, in both builds, but side by side somewhat more often: 17 of 20 samples, against 14 of 20. (Half of each were taken with an earlier limit, which doesn't affect 8 KB files.) It usually took four connections to finish, in place of three. The times above press **Retry** at once, which a person doesn't.

- **The main actor** first had more to do at once. On an iPad Pro (M5), 8 to 15 of 100 files of 8 KB finished back to back, about 5 ms each for protection and two saves, so its longest delay rose from 24 to 64 ms at 40 ms and from 27 to 75 ms at 150 ms (traced, medians of 2 and 5). Now files that arrive together finish one at a time with a turn for other work between them, the last of those waiting starts the next ones, and files opened together share the save that records their versions. On the MacBook Air, traced, medians with ranges:

  | Files | Added delay | | One at a time | Side by side, before this | Side by side |
  |---|---|---|---:|---:|---:|
  | 100 of 8 KB | 40 ms | Longest delay | | 83 ms (56-310) | 32 ms (25-35) |
  | 12 of 8 KB | none | Longest delay | 8 ms (8-11) | 4 ms (1-4) | 1 ms (1-3) |
  | 40 of 60 KB | 40 ms | Longest delay | 30 ms (25-46) | 45 ms (37-90) | 35 ms (29-40) |
  | 40 of 60 KB | 40 ms | All delays over 16 ms | 757 ms (560-958) | 448 ms (368-485) | 578 ms (557-693) |
  | 100 of 8 KB | none | All files | 1,269 ms (1,110-1,338) | 566 ms (546-674) | 406 ms (346-510) |

  What is left is mostly one question to the system, how much storage is free, at 20 to 40 ms a time on that Mac at 40 ms. It is quick only when asked again within one pass of the main loop, so files of 60 KB, which mostly arrive singly, cost more here than before this change, though less in all than one at a time. The Air was busy with other work (load averages of 33 to 41 as the sets began, 57 to 77% of the CPU idle) and the builds took turns. For 100 files of 8 KB with no delay the longest delay isn't settled: 29 ms (10-103) against 11 (11-29) one at a time and 44 (32-140) before this, but three of the five runs met a stall in the system, two of them a single write of the list.

`OverlappedDownloadTests/testSideBySideDownloadsBenchmark` compares one and sixteen at a time on a device, within this code. It isn't a before and after: with one at a time a small file still takes the new path, and files over 192 KiB run the same way in both. For that, build 681650c as well. It is given a server's details as `PerformanceBenchmarkTests.testTransport` is, and files named by their SHA-256. In CI it runs once, on four tiny files of the OpenSSH fixture.

## Uploads and copies, 21 November

Uploads, and copies from one server to another, are new ([what they do](TRANSFERS.md)). Their cost was measured as it was built, on a MacBook Air (M3), macOS 27.2, loopback OpenSSH through `scripts/latency_proxy.py`, with the upload and copy lines added to `LatencyBenchmarkTests`. Medians of five runs at 40 ms and three at 150 ms.

| | 40 ms | 150 ms |
| --- | ---: | ---: |
| Upload 50 B, a channel of its own | 460 ms | 1,561 ms |
| Upload 50 B, in a queue | 283 ms | 939 ms |
| Upload 3 MiB, a channel of its own | 558 ms | 1,896 ms |
| Upload 3 MiB, in a queue | 369 ms | 1,267 ms |
| Copy 3 MiB between two connections, channels of their own | 982 ms | 3,308 ms |
| Copy 3 MiB between two connections, in a queue | 612 ms | 2,052 ms |
| Download 3 MiB (unchanged) | 510 ms | 1,737 ms |

**What limits an upload** is round trips, as it does a download: about seven for a queued file.

- *Naming a file costs two round trips, on purpose.* It first looked at the name and renamed, and for a while sent the look with the close to save a round trip (229 ms and 785 ms for the queued 50 B file). A look and a rename only refuse a taken name on a server whose rename does, so a file now takes its name by a hard link, refused in one step on any server that has the extension, and its partial name is removed afterwards: one round trip more than the fastest version. The two can't go out together: a refused link followed by a removal that succeeded would lose the bytes.
- *A queue shares one SFTP channel on each server*, as an offline folder's files do (`SnapshotTransferBatch`): the open, subsystem, version and close of a channel are four of a small file's round trips. A copy shares one on the server it reads from as well. A file that is refused closes only its own handle; a deadline or cancellation closes the channel, and the next file opens another.
- *The write window starts at 32 requests*, 1 MiB, where a download's read window starts at 16. A transfer's connection carries no browsing to hold up, and a file of a few mebibytes goes in a round trip or two fewer. It still grows to 128 and shrinks back, by `TransferPacing`.

The queue keeps each server's connection open until it has nothing left for it, so only the first file pays for the handshake. Downloads gained [their own reuse policy](#adjacent-downloads-11-december) on 11 December.

**On a phone.** An iPhone 17 Pro (Debug build, separate bundle ID) ran the `upload`, `copy` and `download` scenarios against the fixture on this Mac over Tailscale, three runs each ([samples](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-21-transfers/iphone-17-pro-tailscale.jsonl)). Each upload and copy was read back over SFTP and compared.

| | Network's own delay | +40 ms |
| --- | ---: | ---: |
| Upload 50 B, in a queue | 147 ms | 393 ms |
| Upload 64 MiB, in a queue | 7.3 MiB/s | 7.6 MiB/s |
| Copy 64 MiB between two connections, in a queue | 6.7 MiB/s | 4.2 MiB/s |
| Download 64 MiB | 11.0 MiB/s | 8.9 MiB/s |
| Peak memory above idle: upload, copy, download | 3.2, 2.7, 1.2 MB | 3.4, 4.8, 1.4 MB |

An upload ran at about two thirds of a download's rate in that session, which left open whether the phone's uplink or the client was slower. Two further measurements say it is the path.

**Against the link itself, on an iPad.** The plain TCP baseline (`linkbaseline`) gained the other direction: a sink that reads a stream to its end, and an upload of the same 64 MiB beside each download. On an iPad Pro 11-inch (M5) over Tailscale to the fixture on this Mac, the same wireless-to-wireless path [measured on 7 November](#the-phones-download-cap-not-the-client), four rotations in one process ([samples](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-21-transfers/ipad-link-baseline.jsonl)):

| iPad ↔ MacBook Air | Median | Each rotation |
| --- | ---: | --- |
| Plain TCP to the iPad | 8.5 MiB/s | 8.4, 8.7, 9.1, 7.6 |
| Plain TCP to the iPad, 8 MiB `SO_RCVBUF` | 10.8 MiB/s | 11.3, 10.4, 11.2, 8.1 |
| Plain TCP to the iPad, two streams together | 12.4 MiB/s | 12.0, 12.6, 12.2, 12.8 |
| Plain TCP from the iPad | 8.6 MiB/s | 9.1, 8.0, 8.0, 9.9 |
| SFTP download | 13.0 MiB/s | 8.9, 13.5, 12.5, 14.0 |
| SFTP upload | 11.5 MiB/s | 6.7, 11.6, 11.3, 12.5 |

An upload moved more than a single plain TCP stream did in either direction, and within about a tenth of a download in each rotation after the first. Nothing above TCP is holding it back on this path.

**With no link, on the Mac.** Over loopback with nothing added, three runs ([samples](https://github.com/eyeb0l/RemoteFiles/blob/44a44de/docs/performance/2026-11-21-transfers/mac-loopback-updown.jsonl)): downloads of 64 MiB ran at 952 MiB/s, uploads at 803 MiB/s and copies between two connections at 631 MiB/s, with 0.9, 0.6 and 2.2 MB of memory above idle. The client's own ceiling is some seventy times what the wireless path carried, in both directions. An upload is about a sixth slower than a download there, which no link in ordinary use would show.

*Not measured:* cellular, a wired or otherwise fast path to a device (the Mac mini of 7 November was not set up again), a capped link, or a server other than OpenSSH. The plain TCP ends were a few lines of Python on the Mac, so their single-stream figures are a floor for the path, not its limit. The proxy adds a fixed delay and nothing else.

*Cost:* one more SSH connection per server while a queue runs; up to 4 MiB of file data in flight per transfer; a second channel on a server a copy reads from and writes to at once, which a server allowing one channel refuses.

**Queueing many files, 29 December.** The queue saved its whole list for every file it was given and three times more as each one ran, encoding every item each time and holding the main actor meanwhile. Copy Here on 500 files, the most the list holds, froze the app for 1.7 s on an iPad Pro 11-inch (M5). Files queued, retried or removed together are now saved once, before the call returns; a save encodes only the items that changed; and a transfer's end and the next one's start are one save. What is on disk when each step returns is unchanged. Both devices ran a transport that finishes at once, so this is the queue's own work and not how long a copy takes. Release builds, interleaved; medians, 10 samples on the iPad through `AppModel`, 6 on the MacBook Air (M3) through the queue.

| | iPad, before | iPad, after | Air, before | Air, after |
| --- | ---: | ---: | ---: | ---: |
| Queue 1 file | 9.5 ms | 7.6 ms | 0.54 ms | 0.29 ms |
| Queue 10 | 26 ms | 8.5 ms | 3.1 ms | 0.43 ms |
| Queue 100 | 192 ms | 10 ms | 82 ms | 1.8 ms |
| Queue 500 | 1,671 ms | 16 ms | 1,553 ms | 7.5 ms |
| Saves to queue 500 | 501 | 1 | 501 | 1 |

Real copies gain the freeze and little more. 500 files of 20 kB over loopback OpenSSH with 2 ms added took 24.8 and 25.6 s, from 26.1 and 27.1, and 100 at 40 ms took 48.7 and 49.1 s, from 50.2 and 51.3. Round trips still decide how long a batch takes.

*Cost:* the encoded list, about 0.5 MB when full, stays in memory. Uploads are still saved one by one as each file is taken in, so that a kill part-way loses none: 500 take 338 ms on the Air, from 1,292.

## Run it

```sh
# Local work and transport, on one checkout. Build first, or use --skip-build.
python3 -B scripts/benchmark_performance.py run --output after.jsonl --label after --rtt 0,5,40,150 --huge

# Compare two recorded files.
python3 -B scripts/benchmark_performance.py compare before.jsonl after.jsonl

# Offline folders, alternating a baseline worktree with this checkout, as on 8 November.
CAND=. BASE=../baseline scripts/benchmark-paired.sh offline.jsonl 0,5,40 2 22502
```

For the generated Mac and device fixtures, `--only` also avoids creating unrelated trees
and payloads for recognised scenarios. The warm-up listing stays, as do the seeded names,
sizes and contents of the selected files. Unknown prefixes get the complete fixture,
and `--huge` still creates the extra directory. Use the same driver and filter for both
sides of a comparison.

To compare fairly, `git worktree add` the baseline, build both, and alternate `run --skip-build --checkout PATH` between them. `--only download,search` narrows the scenarios, `--mbit 100` caps the rate. `--only upload,copy` sends a 64 MiB file to the fixture's `uploads` folder and copies it between two connections, as a queue would, reads both back over SFTP to compare, and records time, throughput and peak memory; it runs on a device as well.

On a phone, build with a separate bundle ID so the installed app is left alone: copy the checkout, replace `dev.iris.RemoteFiles` with `dev.iris.RemoteFilesBench` in its `project.pbxproj`, then:

```sh
xcodebuild build-for-testing -project RemoteFiles.xcodeproj -scheme RemoteFilesCoreCI -configuration Release \
  -destination 'id=DEVICE' -derivedDataPath DD -allowProvisioningUpdates ENABLE_TESTABILITY=YES

# Folder screen and local work, no network.
TEST_RUNNER_REMOTEFILES_PERFORMANCE_BENCHMARK=1 xcodebuild test-without-building -xctestrun DD/Build/Products/*.xctestrun -destination 'id=DEVICE' \
  -only-testing:RemoteFilesTests/PerformanceBenchmarkTests/testFolderScreen -only-testing:RemoteFilesTests/PerformanceBenchmarkTests/testLocalWork

# Transport. The address must be one the phone can reach: Little Snitch on this Mac lets the phone in over Tailscale but not the LAN.
python3 -B scripts/benchmark_performance.py device --output phone.jsonl --label after --xctestrun DD/Build/Products/*.xctestrun \
  --udid DEVICE --address MAC_ADDRESS --rtt 0,40
```

While that runs, a relay puts the fixture's SSH daemon on `MAC_ADDRESS`, and the phone is handed a key made for the run. The key is marked `restrict`: it can run commands and use SFTP as your account, which the scenarios need, but cannot forward ports or open a terminal. Run it on a network you trust.

Against a server you already run, such as the Linux guest above, alternating builds:

```sh
python3 -B scripts/benchmark_performance.py server --output linux.jsonl --checkout before=../before --checkout after=. \
  --port 22401 --user ubuntu --key KEY --host-key HOST_KEY.pub --root /srv/rf/bench --only assisted,bulk --rtt 0,40,150
```

The `assisted` scenarios search the guest's `tree`, `big` and `docs` folders with the helper and with the walk; `REMOTEFILES_BENCHMARK_ASSISTED_MODE=helper` or `walk` runs one. `bulk` builds an index of `REMOTEFILES_BENCHMARK_BULK_ROOT`. `--cold-command` empties the server's caches before each search sample. `windowpairs` rotates a read window fixed at 16, a growing one and one fixed at 64 in one process, and records how far each grew. `linkbaseline` rotates SFTP with a plain TCP read of the same file: `REMOTEFILES_BENCHMARK_RAW_PORTS` lists ports on the server's host, or `HOST:PORT` elsewhere, that send `big-64m.bin` and close, such as a loop of `nc -l`; the two-stream arm also reads from the next port up, and `REMOTEFILES_BENCHMARK_SFTP_PORTS` lists other ports of the same server, such as one without the proxy. `REMOTEFILES_BENCHMARK_RAW_SINK_PORTS` lists ports that read a stream to its end and then close, for the other direction, and adds an upload of 64 MiB beside each download; on a device these are passed as `TEST_RUNNER_…`. For 120 Hz frames, give the benchmark host an Info.plist with `CADisableMinimumFrameDurationOnPhone`; `REMOTEFILES_BENCHMARK_FRAME_RATE=60` asks for 60 Hz in the same build. `REMOTEFILES_BENCHMARK_SCROLL_START=0.7` starts `testFolderScreen`'s steady scroll 70% of the way down, where `List`'s work for each cell is largest, and `testFolderScreenFiltering` narrows, clears and widens a filter on the folder screen. `offline` saves the generated `offline` trees (`small50`, `tiny400`, `mixed`; `REMOTEFILES_BENCHMARK_OFFLINE_TREES` narrows them), then times folder taps during a save and cancelling or dropping one; `REMOTEFILES_BENCHMARK_OFFLINE_EXTRAS=0` skips those, `REMOTEFILES_BENCHMARK_OFFLINE_SAVES=0` keeps only them, and `REMOTEFILES_BENCHMARK_OFFLINE_ARMS=shared1,shared16` rotates transfer policies in one process. `windowtaps` rotates read-window policies with folder taps during each download; give it `--mbit`. `pipeline` runs a live contents search and an index build of the same tree.

Keep the phone unlocked and allow Local Network on first run. Links vary, so alternate short runs and compare pairs, as for downloads above. Remove the host afterwards with `xcrun devicectl device uninstall app`; it is `dev.iris.RemoteFilesBenchTestHost`.

Nothing in the harness fails on a timing, because shared machines are too noisy for that. `PerformanceBenchmarkTests` runs once in CI at its smallest size, so it can't rot without anyone noticing. To catch a regression, compare against a kept baseline when changing listing, search, reads, rows or transfers.

## Scrolling deep in a large folder, 18 November

On an iPad Pro 11-inch (M5), iPadOS 27.2.1, Release builds, Instruments' Animation Hitches
template recorded runs of consecutive dropped frames while a 1,000-entry folder was scrolled to its
end: 0.2-0.75 seconds at a time, on the first and second open. In each run a quarter to a third of
the main thread's samples were in SwiftUI's List configuring a new cell's separator
([evidence](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-follow-up)).

**Cause.** To draw a cell's separator, `List` finds the cell's row by counting the rows of its
section from the start (`ListDiffable.rowIndex(at:)` → `Collection.index(atOffset:)` →
`ShadowRowCollection.index(after:)`), so each cell costs more the further down it is. Nothing about
the rows themselves decides it: on an iPad Pro 11-inch (M5) Simulator, with the same 24 flings
through the demo's 1,000-entry folder, the walk's share of main-thread samples was the same with the
empty-state row moved into an overlay (3.6%), with separators hidden (3.7%) and with both (3.4%) as
before (3.3%). It rose from 0.4% of the first part of a run to 6% near the end.

**Change.** The folder's rows are now in header-less sections of a power of two near the square
root of their count: 32 rows up to 1,024 entries, 128 at 10,000, 512 at 100,000. The walk only
counts a section's rows; in the same flings it stayed at 0.2-0.4% throughout. Each new set of
visible rows gives the sections new identities, so SwiftUI replaces them rather than moving rows
between them. `FolderView.swift` explains both choices.

Simulator, Release, alternating builds of one binary, medians of six runs
([samples](https://github.com/eyeb0l/RemoteFiles/tree/44a44de/docs/performance/2026-11-18-folder-sections)):

| | Entries | One section | Sections |
|---|---|---|---|
| Scrolling from 70% down, 95th-percentile frame | 10,000 | 57 ms | 17 ms |
| | 100,000 | 268 ms | 17 ms |
| Frames missed while scrolling there | 100,000 | 20% | 1.1% |
| First rows on screen | 100,000 | 1,255 ms | 670 ms |
| Longest frame narrowing a filter to 5,829 rows | 100,000 | 614 ms | 106 ms |
| Longest frame widening it to 39,766 rows | 100,000 | 424 ms | 139 ms |
| Longest frame while a folder arrives | 10,000 / 50,000 / 100,000 | 84 / 85 / 112 ms | 97 / 122 / 143 ms |
| Scrolling at the top, and 1,000 entries throughout | | equal within noise | |

Two other shapes were rejected. Sections of 50 rows made 2,000 sections at 100,000 entries, and the
first rows took 1.9 s; sections keep a cost per section. With fixed identities, rows that arrive or
are filtered out shift every later row into another section, and one update while 100,000 rows
arrived took up to 958 ms. *Cost:* while a large folder arrives, its longest frame is 13-37 ms
longer. A refresh replaces every section; a hosted test checks that the row at the top stays where
it was.

**On the iPad.** The same iPad, scrolling the same 1,000-entry folder over SFTP to its end by hand,
with Animation Hitches recording 60 seconds from launch; one run of each, launched from one Release
build:

| | One section | Sections |
|---|---|---|
| Hitches, total | 22, 383 ms | 13, 183 ms |
| Runs of consecutive dropped frames | 10 frames, then 6 longer ones | one of 9 |
| Main-thread samples walking the rows | 13% (35% within the runs) | 0.9% |

The walk is gone; what remains in the run of dropped frames is SwiftUI creating new cells and
measuring their rows during a fast flick. One hand-scrolled run each varies with the flick, so the
hitch counts show a direction, not a size. The scripted flings through the demo's 1,000-entry folder
dropped no frames with either list. *Not shown:* how large folders behave on the device; those
figures are from the simulator.
