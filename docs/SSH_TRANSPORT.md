# SSH transport

[Documentation](README.md) · [Server compatibility](SERVER_COMPATIBILITY.md) · [Performance](PERFORMANCE.md)

`SFTPRemoteFileService` talks to servers through Citadel and NIOSSH, both vendored with local patches. Their
provenance notes say what was changed and why: [Citadel](../Vendor/Citadel/UPSTREAM.md) and
[NIOSSH](../Vendor/swift-nio-ssh/UPSTREAM.md). This page describes how the app uses them.

## Channels and deadlines

Requests reuse one SSH connection. If it has ended, the next request someone makes reconnects; there is no
reconnect loop. Listings, metadata and document reads share one SFTP channel, so each doesn't pay for opening a
channel, starting the subsystem and agreeing a version. Searches and prefetch share a second. Downloads, media
and exports have their own, so bulk reads never queue ahead of browsing. The files of one offline folder save
share one channel, and so do adjacent managed downloads. [Server compatibility](SERVER_COMPATIBILITY.md#session-channel-limits)
covers servers that allow fewer.

- A cancelled caller returns at once. Its operation drains the request under way and closes its handles.
- A failed or cancelled operation retires the shared channel once its other users finish. The next operation opens
  a fresh one.
- Listings and document reads time out after 15 seconds; a browsing listing gets longer while entries keep arriving.
  A timeout marks the channel as closing before it is reported, so no later operation reuses it.
- If the server hasn't confirmed a close within five seconds, the app closes the SSH socket. Other work on it ends,
  and the next request reconnects. This includes handle closes that were left to finish on their own.
- Identical listings and reads under way are shared, with a waiter for each caller. Cancelling the last waiter
  cancels the request. Closing a host cancels that host's requests.

An operation cut off by its connection or channel closing reports "The SSH connection ended. Refresh to
reconnect."

## Listings

A listing sends `realpath` and `opendir` on the requested path together, keeps several `readdir` requests in
flight (16 for browsing, 8 for searches and other walks) and sends `close` after the last without waiting. It
doesn't rely on the server answering one handle's requests in order, which SFTP version 3 doesn't promise.

The server resolves both opening requests from the same path, one after the other. A symbolic link swapped between
them could label a listing with its previous target. The sequential requests this replaced had the same gap, for a
whole round trip.

OpenSSH returns at most 100 names for each `readdir`, and each full batch took about 25–35 ms of server time on the
Mac used for these runs. Medians of seven from `scripts/benchmark-latency.sh`, two rounds each, when eight requests
were kept in flight:

| Operation | 40 ms RTT, before → after | 150 ms RTT and 20 Mbit/s, before → after |
| --- | --- | --- |
| List folder (14 entries) | 221–228 → 140–144 ms | 780–787 → 466–476 ms |
| List 1,000 entries | 974–982 → 385–401 ms | 2,759–2,781 → 733–797 ms |
| Connect and list folder (cold) | 534–540 → 460–475 ms | 1,862–1,876 → 1,545–1,580 ms |

The cost is that queued `readdir` replies can delay another request on the same channel by their server time.

## Reads

Files are read in 64 KiB requests: up to 32 in flight for a preview, and 16 for a transfer, growing to 64 on a fast,
distant connection. Bytes are delivered strictly in file order. The size limit applies to every reply, and one byte past
the expected end is requested to detect a file that grew. A short read is a gap to fill, not the end of the file. Once a filled gap
confirms the server's maximum read size, later requests use it.

NIOSSH sizes each channel's receive window to the client's maximum packet size. Its 128 KiB default would cap a
transfer near 64 KiB a round trip, so the app sets 8 MiB.
