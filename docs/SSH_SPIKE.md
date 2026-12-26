# SSH/SFTP dependency spike — 22 September 2026

This records the dependency decision and the tests that informed it. For current
build and verification commands, see [Build and test](DEVELOPMENT.md); the
vendored packages' `UPSTREAM.md` files are the source of truth for their patches.

Citadel is retained behind `SFTPRemoteFileService`. Its exact upstream source revision is
`ae8562f895de06ccb86fdb1cbb65fd99c8976e12`. The MIT-licensed source is vendored in
`Vendor/Citadel`. The original two connection-lifecycle patches have since been joined by
authentication, SFTP, key-import and bounded-exec changes recorded in
[source provenance](../Vendor/Citadel/UPSTREAM.md). The [local maintenance and optional release
migration guide](CITADEL_UPSTREAM.md) tracks when the vendored package can be removed.
Transitive dependency versions are recorded in the checked-in package resolution files.

The SSH protocol implementation is `NIOSSH` from `github.com/Wellz26/swift-nio-ssh`, a GitHub fork of
`Joannis/swift-nio-ssh`. Upstream Citadel depends on this fork
with a `0.3.4..<0.4.0` range. Because this package handles host-key verification and authentication, the
original root manifest pinned the exact revision `d88989f3d3bb1dfb2a38ce4af598afbf7fc3095c`, which the fork's
annotated `0.3.7` tag pointed to when checked on 19 October 2026. The same pinned source is now vendored in `Vendor/swift-nio-ssh`, with a small RFC 8332
client-authentication patch that separates the signature algorithm from the public-key encoding.
RSA identity authentication uses SHA-512/SHA-256; public keys retain `ssh-rsa` encoding.
See its `UPSTREAM.md` for the exact changes. Future updates remain explicit source changes.

## Why the local patch exists

The upstream `SSHClient.connect(on:settings:)` route crashed a real OpenSSH test at
`NIOCore/ChannelPipeline.swift:1208: Precondition failed`: its synchronous pipeline setup
ran outside the event loop. Its normal `connect(to:)` route sets up the pipeline correctly,
but does not expose a socket until authentication finishes. That prevents callers from
closing an in-flight connection immediately.

The local patch adds `SSHClientSettings.onChannelCreated` to the existing event-loop
initializer and makes the handshake promise fail on `channelInactive`. RemoteFiles uses
the normal connection API, retains the socket from creation, and closes it for cancellation,
timeouts, trust failure, disconnect, or backgrounding. No cipher, KDF, cryptography, or SSH
algorithm defaults were changed. Citadel's deprecated algorithms are no longer vendored.
The unused upstream example/test targets and example-only ColorizeSwift dependency were
removed from the vendored package manifest.

Upstream Citadel's directory helper leaves its directory handle open. The vendored copy now
closes it (see [source provenance](../Vendor/Citadel/UPSTREAM.md)), so listings, metadata and
document reads share one SFTP channel per SSH session instead of paying the channel-open,
subsystem and version round trips on every operation. A cancelled caller returns immediately
while its operation drains the in-flight request and closes its handles. Any failed or
cancelled operation retires the shared channel once its other users finish; the next operation
opens a fresh one. A timed-out operation's deadline marks the channel closing before the timeout
is reported, so no later operation reuses it. If a browsing or walk request is still waiting five
seconds after its channel was asked to close, the app closes the SSH socket. This also applies to
unanswered deferred handle closes. Other work on that socket ends and the next request reconnects.
Coalesced lists and reads keep a waiter per caller. Cancelling the last waiter cancels the transport
request. Closing a host cancels that host’s requests. A successful live preview check invalidates a
fresh cached file if its stored version differs from the live size and modification time.
Image, media and export transfers keep their own child channel, closed on
completion, cancellation or timeout, so bulk reads never queue ahead of browsing requests.
The files of one offline folder save share a single child channel instead, several at a time,
closed when the save ends or on cancellation or timeout ([details](PERFORMANCE.md#offline-folders-one-channel-sixteen-files-at-a-time)).
Adjacent managed downloads on the same route also share a channel until the queue drains,
changes route or stops. A failed open or a dead channel is retired before another file uses the batch.
A late failure from an earlier open cannot retire its replacement.
An offline save skips link-target lookups. Its next few folders are listed ahead on the session's walk channel, over a session already open, and taken up in walk order
([details](PERFORMANCE.md#offline-folders-listing-ahead-while-files-run)).
On a server with few session slots, walks share browsing after a channel refusal. An idle or draining
walk channel is reclaimed when needed for an isolated transfer; two slots suffice for browsing and
one transfer. On a server allowing one, browsing lends its slot to a transfer and waits, outside its
deadline, for it back; a folder save returns it between files when browsing is waiting.
[Server compatibility](SERVER_COMPATIBILITY.md) records the behaviour and acceptance.
A listing canonicalizes its path once and skips Citadel's repeated `realpath`, saving one round
trip per folder. Folder listing and downloads remain read-only. For an explicit same-connection
copy, Citadel can send the advertised version 1 `copy-data` extension with bounded ranges and
open handles on that channel ([copy checks and fallback](TRANSFERS.md#connections-and-background-behavior)).

Listings used to cost one round trip per request: `realpath`, `opendir`, one `readdir` per batch, a
final `readdir` for EOF and `close`. OpenSSH's sftp-server returns at most 100 names per `readdir`, and
on this Mac each full batch also costs about 25–35 ms of server time (an `lstat` and `ls -l` line per
entry), so 1,000 entries took 14 sequential round trips plus that server time. Now `realpath` and
`opendir` on the requested path go out together, eight `readdir` requests stay in flight, and `close`
follows the last of them without waiting. Any folder within one batch takes three round trips instead of
five, and a large folder is paced by the server instead of the RTT. The server resolves both opening
requests from the same path back to back; a symlink swapped between them could label a listing with its
previous target, as could a swap during the full round trip between the old sequential requests.
Pipelining does not rely on the server answering one handle's requests in order, which SFTP v3 does not
promise; see the [provenance](../Vendor/Citadel/UPSTREAM.md) for the EOF, error and cancellation rules.
Interleaved runs of `scripts/benchmark-latency.sh` (median of seven, two rounds each) against the
revision before this change measured:

| Operation | 40 ms RTT before → after | 150 ms RTT, 20 Mbit/s before → after |
| --- | --- | --- |
| List folder (14 entries) | 221–228 → 140–144 ms | 780–787 → 466–476 ms |
| List 1,000 entries | 974–982 → 385–401 ms | 2,759–2,781 → 733–797 ms |
| Connect + list folder (cold) | 534–540 → 460–475 ms | 1,862–1,876 → 1,545–1,580 ms |

Up to eight queued `readdir` replies can delay another request on the shared channel by that much server
time, about 0.2–0.3 s for full OpenSSH batches on this Mac.

Citadel's `readAll` trusts the initial stat size. The adapter instead keeps up to eight 64 KiB
reads in flight (sixteen for transfers), delivers bytes strictly in file order, applies the
configured limit to every response, and probes one byte beyond the limit to detect growth. A
short read is treated as a gap to fill, not EOF; once a filled gap confirms the server's
maximum read size, later requests and the adaptive transfer window use that size. NIOSSH sizes each channel's receive window to the
client's maximum packet size; its 128 KiB default capped transfers near 64 KiB per round trip, so the
adapter sets 2 MiB. With a 40 ms simulated RTT a 3 MiB download fell from about 2.2 s to 0.6 s
(`scripts/benchmark-latency.sh`). An explicit 15-second
operation deadline bounds connection/list/read operations; the dependency also has a
10-second login timeout. Requests reuse an existing SSH connection without automatic
reconnect loops. A deliberate next request reconnects if the connection has ended. An operation
interrupted by the connection or its channel closing reports "The SSH connection ended. Refresh to
reconnect." rather than NIO's "Already closed" or "Output closed".

## Independent test environment and results

Test host: macOS 27.0 (26A428), Xcode 27.0 (27A266a), Swift 5 language mode, system
OpenSSH 10.3p1 / LibreSSL 3.3.6. The server is `/usr/sbin/sshd` with a temporary, loopback-only
configuration at `127.0.0.1:22222`, temporary host/identity keys, and a temporary authorised
fixture directory. Password/PAM authentication is disabled. The launcher removes its files
and terminates its server after the run. Existing SSH files, Remote Login, sshd settings,
firewall, and Tailscale configuration are untouched.

The macOS core run at 13:17:04 local time passed **30 XCTest tests, zero failures**
in 3.58 seconds. Two subsequently added deterministic receive-time growth tests also passed
on macOS. The complete final suite then ran on **iPhone 18 Pro / iOS 27.0 Simulator at
13:22:28: 32 XCTest tests passed, zero failures**, including the real OpenSSH fixture and
actual device-only, unlocked-accessibility Keychain storage attributes/save/reload/delete.
The simulator test host was ad-hoc signed with `CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`.
The earlier unsigned run failed Keychain with `-34018`; signing fixed it without custom
entitlements or a personal development team. The 32 tests are 2 bounded-reader, 7 document-policy,
5 identity/trust, 5 real transport, and 13 state/persistence tests. The macOS and iOS-specific
identity suites each have five cases; macOS runs the full ssh-keygen parser matrix while iOS
runs the actual Keychain case. These are not physical-iPhone or cellular/Tailscale results.
Final application Simulator/device build evidence is recorded separately in `PREVIEW_STATUS.md`.

Verified against this OpenSSH server:

- On-device-style generated Ed25519 private key authenticated and read Markdown.
- Ordinary `ssh-keygen -t ed25519` unencrypted and default encrypted imports authenticated.
- Unknown host and a deliberately mismatching fixture trust record failed before user
  authentication; the fixture log recorded neither an accepted nor failed public-key offer.
- Canonical paths, Unicode/spaces, dotfiles, empty folders/files, a 1,000-entry directory,
  a resolved symlink, permission denial, missing files, oversized files, exact byte limits,
  reused authentication, and explicit disconnect/reconnect.
- A separate silent TCP fixture proved cancellation of an in-flight handshake returned
  within two seconds, and a configured one-second deadline within 2.5 seconds. The combined
  cancellation/deadline test completed in 1.198 seconds on the final simulator run.
- An in-process relay in front of the OpenSSH fixture holds the server's replies, then delivers
  them or drops the connection. A listing that times out, or a cancelled one whose deadline
  passes, leaves the next listing on a fresh SFTP channel over the same connection; a dropped
  connection fails the in-flight listing at once as an ended connection, and the next listing
  reconnects.
- The receive-time helper used by production rejected controlled growth from a 4-byte initial
  stat to 9 received bytes with an 8-byte limit. A separate case proved short reads continue and
  an exact-limit read probes for EOF. These are deterministic byte-receiving tests, not a
  claim to have scheduled a growing file on the independent OpenSSH server.
- Unit tests verified encrypted representation preservation, no private material in
  metadata, missing/wrong passphrases, malformed/public-only keys, deletion safeguards,
  trust persistence/reset, and unlocked identity clearing.

## Verified key matrix

| Input | Result |
| --- | --- |
| Generated Ed25519 | Authentication and SFTP passed |
| OpenSSH Ed25519, unencrypted (`none`) | Import, authentication and SFTP passed |
| OpenSSH Ed25519, default ssh-keygen encrypted AES-256-CTR/bcrypt 16 | Import, authentication and SFTP passed |
| OpenSSH Ed25519, AES-128-CTR/bcrypt 16 | Parser import passed; separate authentication not exercised |
| OpenSSH RSA 2048, unencrypted and AES-256-CTR/bcrypt 4 | Import, authentication and SFTP passed on macOS and hosted iOS |
| OpenSSH RSA 4096, unencrypted and AES-256-CTR/bcrypt 4 | Import, fingerprint parity and biometric-copy round trip passed on macOS |
| OpenSSH ECDSA P-256/P-384/P-521, unencrypted and AES-256-CTR/bcrypt 4 | Import, authentication and SFTP passed on macOS and hosted iOS |
| RSA SHA-256 fallback with SHA-512 and SHA-1 disabled on the server | Authentication and SFTP passed |
| Missing passphrase | Specific missing-passphrase error |
| Wrong passphrase | Specific failed-decryption error |
| bcrypt rounds 32 | Explicit unsupported-format rejection |
| AES-256-CBC | Explicit unsupported-format rejection |
| Public-key-only input | Specific public-key-only error |
| Malformed input | Specific malformed-key error |

The supported parser policy is single-key OpenSSH Ed25519, RSA (2048–8192 bits) and ECDSA
(P-256/P-384/P-521), with no encryption or AES-128/256-CTR and bcrypt rounds 1–31 (1–32 since
December 2026, so the `bcrypt rounds 32` row above records the policy at the time of the spike).
The table distinguishes tested values from that permitted range; every round count and RSA
size was not tested. PEM/PKCS#8 and hardware security keys remain unsupported. The app never
recommends removing protection from an existing key. See [key support](KEY_SUPPORT.md).

## Reproduce

```sh
scripts/test-openssh.sh swift test

scripts/test-openssh.sh xcodebuild test \
  -project RemoteFiles.xcodeproj -scheme RemoteFiles \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -collect-test-diagnostics never -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
```

The script creates fresh fixtures for each run. It also exports `TEST_RUNNER_REMOTEFILES_*`
variables for an `xcodebuild test` command using an iOS XCTest target. Tests skip explicitly
when fixture variables are absent. A skip must not be described as a passed SFTP test.
A custom unused loopback port can be selected with `REMOTEFILES_TEST_PORT`.

Measured macOS loopback sample (13:09:44 run):

| Operation | Result |
| --- | --- |
| Cold connection/authentication | 49.3 ms |
| Cold directory including connection | 67.2 ms |
| Warm read of 173,321-byte report | 4.86 ms; four requests including EOF |
| Warm 1,000-entry directory | 217.3 ms |
| Journey total file bytes/read requests | 173,419 bytes / 9 requests |
| Authenticated connections before explicit disconnect | 1 |

These are one local loopback sample and are not iPhone/cellular performance claims.
The final simulator run measured a 90.4 ms cold connection, 119.6 ms cold directory including
connection, 9.97 ms warm 173,321-byte report, and 598.1 ms 1,000-entry directory. The simulator
reused one SSH connection for the browse/read journey. These samples vary with local simulator
and build load; they do not establish remote-network or UI-hitch performance. Later samples
belong in `PREVIEW_STATUS.md` and do not replace physical-device profiling.

Remaining validation: physical iPhone outside local Wi-Fi over Tailscale; denied local-network
permission; iOS background/foreground behavior with actual networking; and remote-file growth
during a read under controlled OpenSSH server timing. Receive-time growth protection is covered
with deterministic chunks through the same helper as production; independent OpenSSH covers
static overflow, short buffered reads, and exact boundaries.
