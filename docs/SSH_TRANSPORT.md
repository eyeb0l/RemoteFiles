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
  A timeout marks the channel as closing before it is reported, so no later operation reuses it. If the server
  sent nothing at all meanwhile, the next request opens a new connection at once.
- If the server hasn't confirmed a close within five seconds, the app closes the SSH socket. Other work on it ends,
  and the next request reconnects. This includes handle closes that were left to finish on their own.
- Identical listings and reads under way are shared, with a waiter for each caller. Cancelling the last waiter
  cancels the request. Closing a host cancels that host's requests.

An operation cut off by its connection or channel closing reports "The SSH connection ended. Refresh to
reconnect." A browsing read that hadn't been answered at all is asked again first, once, on a new connection.

## Silent connections

A connection can die without either end being told: the phone leaves Wi-Fi for cellular or gets another address, a
VPN goes up or down, or a router forgets a connection nobody was using. When a socket's own address goes away, iOS
keeps the socket and stays quiet, in case the address returns. A new connection would work, but requests on the old
one wait out their deadline.

So while a folder listing, a document read or a link waits (`performRead`):

1. After one second without a byte from the server, on any channel, the app sends one `keepalive@openssh.com`
   request. The SSH server answers it itself, even when its disk or SFTP process has stalled, and a server that
   doesn't know it must refuse it.
2. After two more seconds of silence, or a third of the time signing in took if that is longer, it opens a second
   connection beside the first. Reads waiting on the same connection share it.
3. Whichever answers first wins. The new connection takes over only once it has signed in, with host keys checked in
   full, and nothing has arrived on the old one meanwhile. The read is then asked again on it, once.

A slow link therefore keeps its connection: a reply arrives before another connection could sign in. Transfers on
the old connection keep their own idle limit, partial copies and resume. Changes to files are never asked again, and
never cause any of this. If the second connection can't be opened, say because a host key needs review, the read fails
at its usual deadline, and the next request connects again and shows why. A connection is replaced this way at most
once a minute.

Limits:

- Everything above shares the read's one 15-second deadline, connecting included; only a listing whose entries keep
  arriving gets longer. A second connection that goes silent too, or an old one that ends late, therefore can't keep
  a tap waiting beyond it. On links with round trips much over a second there isn't time for both: the read fails at
  its deadline, and the next one uses the new connection, even if it is still being opened, provided the server has
  answered on it within the last few seconds.
- Silence is counted from the start of the read. If the connection dies after anything has arrived since then, even
  on another channel, the read fails at its deadline and its connection isn't replaced. The next request hears
  nothing from the start, so it is answered by a new connection as above.
- A server that ignores the keepalive, against [RFC 4254](https://datatracker.ietf.org/doc/html/rfc4254#section-4), and
  takes longer to answer than steps 1 and 2 and signing in, is taken for dead. That costs one more login: the read is
  asked again, and a transfer on the old connection finishes there. As for any abandoned read, one that the old
  connection still hasn't answered after its deadline and the five-second grace closes that connection.

Nothing runs while the app is idle. Going to the background closes connections, so returning always opens new
ones. A change of network path isn't acted on by itself: a VPN such as Tailscale keeps its connections through one, after
a few seconds' silence.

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
