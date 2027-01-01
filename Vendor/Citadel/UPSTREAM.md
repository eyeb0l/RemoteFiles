# Citadel source provenance

Vendored from https://github.com/orlandos-nl/Citadel at exact revision
`ae8562f895de06ccb86fdb1cbb65fd99c8976e12` on 22 September 2026. Upstream MIT license is retained.

## Upstream status

Checked 29 October 2026: upstream `main` and the latest published release `0.12.1`
still resolve to the original revision above and do not contain these cancellation
hooks. Contribution: [Citadel #145](https://github.com/orlandos-nl/Citadel/pull/145). This includes direct/jump channel
creation, prompt handshake failure on close, and bounded exec-channel ownership.
Upstream monitoring has stopped; RemoteFiles maintains these patches independently.
The contribution, commit `e5538af` on top of `0.12.1`, is not a released dependency.

Return to a published release only if its tagged source, not its release notes or `main`, has every local change
described below or a verified replacement. Then update both `Package.resolved` files, keep the separately patched
`swift-nio-ssh` package and resolve only one copy of it, and pass full acceptance before removing this directory.

`SFTPIntegrationTests.testCitadelJumpChannelCloseFinishesHandshakeWithoutClosingParent`
guards prompt completion for immediate/delayed child closure and continued parent SFTP use.

## What is not vendored

RemoteFiles is a client that opens SFTP and exec channels, so the vendored copy leaves out what it never
calls. All of it is in the pinned upstream commit.

- The SSH and SFTP server, with its exec, shell and forwarding delegates, and the example server.
- Remote port forwarding, PTY and TTY sessions, automatic reconnecting, connection pool settings and key
  type detection. `SSHClient.connect(to:)` and `jump(to:)` are the only ways to connect.
- SFTP calls with a `send…` form that RemoteFiles uses instead, and calls it has no use for: `getAttributes`,
  `setAttributes`, `readAttributes`, `readAll`, `write`, `rmdir`, `withFile` and `withSFTP`.
- `SSHAlgorithms`, with the `diffie-hellman-group14` key exchanges, the `aes128-ctr` cipher and the
  SHA-1 RSA keys it could switch on. None was ever enabled. The vendored NIOSSH offers only AES-GCM
  and OpenSSH ChaCha20-Poly1305. The removed CTR cipher compared packet MACs with `==`, which
  isn't constant-time, so restore it only with that fixed.
- `bcrypt.c`, the password hash. `bcrypt-kdf.c` derives from it and now carries its licence notice.

Upstream refused a channel the server opened unless a forwarding handler was registered for it. The client's
NIOSSH handler now refuses every one. It must keep an initializer that fails, because NIOSSH accepts a
channel when there is none.
`SFTPDirectoryReadTests.testChannelsTheServerOpensAreRefusedAndTheConnectionStaysUsable` covers each type.

`writeSSHString`, `writePositiveMPInt` and `writeCompositeSSHString` moved from the removed algorithm files to
`ByteBufferHelpers.swift`, and what is left of `Server.swift` is in `SSHProtocolOption.swift`.

## Local changes

`SSHAuthenticationMethod.swift` adds asynchronous session password and keyboard-interactive
providers. It discovers methods with `none`, refuses success on discovery and offers a password
only once. A partially accepted public key or password can continue with keyboard-interactive.
The handler receives each zero-prompt notice as its own round and returns an empty response
after presentation, including when the server waits for out-of-band approval. The separate
`loginTimeout` in `ClientSession.swift` allows a bounded time for input without changing TCP
connection timeouts. Covered by `SessionAuthenticationTests` in RemoteFiles.

`Sources/Citadel/ClientSession.swift` defaults to the configured `SSHClientSettings.connectTimeout` for login on direct and
forwarded channels, replacing the fixed ten-second deadline, and cancels that scheduled timeout task once authentication succeeds, fails, or closes. `SSHClientSettings.onChannelCreated`
is called by the existing NIO channel initializer. This lets RemoteFiles cancel or time out a connection by
closing its actual socket before host-key verification or user authentication completes. The handshake
handler also observes `channel.closeFuture` and fails its pending promise, so cancellation does not
have to wait for the login timer. This replaces the original
`channelInactive` override: upstream NIOSSH consumes that event, and a jump connection retains its
handshake handler while awaiting authentication. Upstream regression tests exposed the resulting
ten-second delay even after closing the forwarded child. The close-future observer captures only the
promise and preserves an already completed authentication result.
A closing channel drops the handler before that observer runs, so its `deinit` now fails the promise with
`ChannelError.ioOnClosedChannel` too, in place of a private type no caller could recognise as a lost connection.

`ClientHandshakeHandler.errorCaught` also closes the channel after failing its promise, once
login has completed. NIOSSH reports a transport failure, such as a packet that does not decrypt,
with `fireErrorCaught` and leaves the connection open. After login the promise is already
fulfilled, so upstream dropped the error: the connection stayed open, its requests never finished
and the peer could keep it buffering. Before login nothing changes: the failed promise ends the
connection attempt and the caller closes the socket, which lets a server finish reporting, for
example, that no algorithm matched. Closing there as well made the two "no common algorithms"
integration tests miss the server's message. A jump connection's handler sits on a forwarded
child channel, where it also catches `tcpShutdown` as the outer connection ends; closing that
child then is harmless. `SFTPDirectoryReadTests.testAPacketThatFailsToDecryptAfterLoginClosesTheConnection`
sends such a packet from an in-process server and requires the client to disconnect.

Reason: the upstream `SSHClient.connect(on:settings:)` alternative invokes NIO synchronous pipeline
operations off the event loop. The unmodified source crashed the independent OpenSSH integration test
with `NIOCore/ChannelPipeline.swift:1208: Precondition failed`. The normal `connect(to:)` flow initializes
its pipeline on the proper event loop but otherwise hides the socket until authentication has finished.

That alternative is no longer vendored: see [What is not vendored](#what-is-not-vendored).

The package manifest removes only the example executable, its ColorizeSwift dependency, and the
upstream test target. The remaining targets and their dependencies are the same. The application
and Xcode `Package.resolved` files pin all resolved transitive dependencies. No cryptography or
algorithm defaults were changed. See [SSH transport](../../docs/SSH_TRANSPORT.md) for how the app uses this package.

`Sources/Citadel/SSHAuthenticationMethod.swift` adds the optional `discoverMethods` argument to
`passwordBased`. RemoteFiles' public-key installer enables it: an SSH `none` offer obtains the
server's advertised methods before a password is offered. A password-disabled server reports
`unsupportedPasswordAuthentication`; a rejected password reports `allAuthenticationOptionsFailed`.
The argument defaults to false for existing callers. Hosted/macOS fixture coverage verifies
unknown/changed host rejection, password-disabled refusal without key writes, and the discovery,
password-offer and rejected-password transitions. This does not change server authentication settings.
The synchronized `hasOfferedPassword` flag lets the installer also refuse a connection that
authenticates using the discovery `none` offer alone, before any remote command is executed.

`SSHClient.openSFTP` in `Sources/Citadel/SFTP/Client/SFTPClient.swift` accepts an optional
`onInitializeSent` callback. After the directory channel has written `SSH_FXP_INIT`, a private
folder download can start opening a second channel on that SSH connection. Both opens still
require a supported `SSH_FXP_VERSION` before returning a client. The callback exposes no channel
or file handle. `SFTPIntegrationTests` holds back both versions to check overlap and cancellation.

`Sources/Citadel/SFTP/Client/SFTPClient.swift` makes `listDirectory` send `SSH_FXP_CLOSE` for its directory
handle after the final `readdir` (and best-effort when a `readdir` fails). Upstream leaves the handle open,
which forced RemoteFiles to open a fresh SFTP channel per operation. With the handle closed, RemoteFiles
reuses one SFTP channel per SSH session for listings, metadata and document reads. Any close status other
than `ok` (including `eof`, which the inbound handler otherwise passes through) fails the listing, so the
caller retires that channel instead of reusing it.

The same method gains an optional `resolvingPath` argument (default `true`, the upstream behaviour).
Upstream repeats `realpath` until the path stops changing, which costs at least one round trip even for
an already-canonical path. RemoteFiles canonicalizes once itself, because it reports that path, and
passes `false` to skip the redundant request.

`listDirectory` also gains an optional `concurrentReads` argument (default `1`, one `readdir` at a time as
upstream). A larger value keeps that many `readdir` requests in flight on the directory handle, so a folder
that fits one reply needs one round trip and a large folder is paced by the server rather than the RTT.
A new internal `sendRequestFuture` queues a request without awaiting it; event-loop tasks run in submission
order, so pipelined requests reach the server in issue order. Responses are consumed in request order and
every issued request is awaited. SFTP v3 does not promise that a server handles one handle's requests in
order (OpenSSH's sftp-server does), so correctness does not depend on it: each `readdir` takes a distinct
batch of the server's directory stream, names that arrive after an earlier request's EOF are kept unless
their exact UTF-8 bytes were already returned (so a rewind cannot repeat entries). Only a surplus
`readdir` status after EOF is ignored. A batch handler's error still fails the listing, and cancellation
is checked while consuming replies, when the handler returns and before reporting success, independently
of refilling the window. After EOF no `readdir` is sent and `SSH_FXP_CLOSE` goes out at once behind
those still in flight, so draining them costs no extra round trip; its status must still be `ok`. An error
before EOF, task cancellation, or a reply other than names or EOF (upstream silently ended the listing on
one) stops new requests, drains those in flight, closes the handle and fails the listing.

The `NAME` decoder checks each filename against its original UTF-8 bytes before the client sees
the reply. A name that would require replacement characters fails that request with
`invalidPayload`, including after EOF, before filtering rewinds. A literal U+FFFD and distinct valid
Unicode spellings are preserved. A well-framed reply retains its request ID so other requests can
drain and the caller can close the handle. Descriptive longnames keep the upstream decoding behaviour.

`SFTPClient` also exposes its child channel's `closeFuture` as a read-only property. Servers that limit
session channels free a slot only once its channel has closed, and a close can begin in several places
(a deadline, cancellation, the connection ending). RemoteFiles waits on it before reopening the channel
a one-channel server lent to a transfer, and before falling back after its Linux search helper ran out of
channels. Nothing else about the channel or its pipeline is exposed.

`SFTPClient.observingRequests` gives each overlapping transfer a view of the same client channel.
The views share the channel's request ID counter, pending replies and negotiated extensions.
Each view reports submission and completion of its own SFTP requests, including pipelined requests
on its file handles. This lets a stopped copy bound unanswered requests on the right connection.
Waiting for the source alone cannot close a healthy destination that another file still uses.
The ordinary client has no observer. The change does not open a channel or alter wire messages.

The vendored SFTP decoder rejects a zero-length frame and any frame larger than 1 MiB as soon as its
four-byte length prefix arrives. The `ByteToMessageHandler` uses the matching
1 MiB-plus-prefix cumulation cap. SFTP v3 has no negotiated maximum; RemoteFiles requests file data in
64 KiB chunks, so the cap preserves its normal transfers while bounding memory committed to an
attacker-controlled incomplete frame.

`listDirectory` also bounds retained results to 10,000 entries and 16 MiB of decoded filename, longname,
attribute-extension, and per-entry storage by default. Both limits are optional parameters so a caller or
test may select a smaller bound. Crossing either limit stops issuing `READDIR`, drains the already-issued
pipeline window, sends one `CLOSE`, and then throws the corresponding `SFTPError`; the existing 1,000-entry
fixture remains below both defaults.

`listDirectory` takes two more optional arguments, both off by default, so upstream behaviour is unchanged
without them. `onBatch` receives each batch as it arrives, which lets a caller show rows early and release
attributes and longnames as it goes; only filenames stay, for the post-EOF de-duplication above. If the first
answer is EOF it receives one empty batch before the `CLOSE` is answered, so a caller always hears that the
folder has opened. `deferringClose` hands over the `CLOSE` as a future and returns as soon as the listing is
complete, saving a round trip; a failed close must still make the caller retire the channel. A window is now topped up only once half of it has been
answered: every read still outstanding at EOF must be drained, so one sent just before EOF would cost a round
trip for nothing, and half a window keeps the server busy. RemoteFiles passes 16 for browsing and 8 for walks.
A `NAME` answer that carries no names fails the listing with `invalidResponse`: the protocol answers EOF when
nothing is left, and an empty batch moved neither limit while still refilling the window, so a server could keep
a listing running indefinitely.

`SFTPClient.sendRealPath`, `sendAttributes` and `sendOpenFile`, and `SFTPFile.sendReadAttributes` and `sendClose`,
queue a request and return a future without waiting. They expose the existing `sendRequestFuture` ordering, so
RemoteFiles can send requests together and still judge each answer in whichever order is safe.

`SFTPFile.sendReadAttributes()` sends `FSTAT` for the open handle, where upstream's `readAttributes()` repeated pathname `STAT`.
RemoteFiles uses those attributes to validate size and type after `OPEN`, so they now describe the opened
object if a pathname is concurrently replaced. This is defense in depth for path races; SFTP v3 still has
no portable handle-relative open operation and this change alone does not make canonicalize-then-open
atomic.

### Opt-in SFTP benchmark instrumentation

Only builds with `-Xswiftc -DREMOTEFILES_SFTP_BENCHMARK` include `SFTPRequestMetrics`.
`SFTPClient.sendRequestFuture` records each numbered request at submission and observes the
same future the caller awaits, including failed writes and channel closure. Counts include
speculative reads and expected error statuses. INIT/VERSION and SSH negotiation are separate
from numbered requests. The process-wide sample retains only aggregates by operation,
without paths, handles, request contents or individual timings. Its latency bins include
local queuing at the channel, server work and reply processing, so they do not measure
network round trips alone. Use `start()` and `stop()` around one isolated scenario at a time.

## RSA and ECDSA identity imports

`ModernIdentityKeys.swift` adds import-only OpenSSH ECDSA P-256/P-384/P-521 parsers
and a modern RSA signer backed by Swift Crypto `_CryptoExtras`. RSA imports enforce
2048–8192-bit moduli, bounded canonical positive mpints, CRT coefficient consistency
and the crypto library's private-key consistency checks. ECDSA imports validate the
curve, private scalar and derived public point. The app compares the derived public
key with the outer container for every algorithm. `OpenSSHKey.swift` rejects trailing
public data and validates every padding byte, accepting a complete padding block.
It also refuses a cipher named without a key derivation, which had AES read its key and IV
from empty arrays, and an empty passphrase, whose bytes were force-unwrapped as a pointer that empty data need not have. The
app's own container check already rejects both before the parser sees them.

`OpenSSH.KDF` accepts 1 to 128 bcrypt rounds where upstream accepts 0 to 31. This accommodates
OpenSSH 10.6's default of 32 and keys made with `-a 64` and `-a 100`. Both the app and Citadel
reject zero, counts above 128, empty salts and trailing options before calling the unchanged
`bcrypt_pbkdf`. `BcryptRoundLimitTests` covers both layers, both AES-CTR modes and the installed
`ssh-keygen` default.

`OpenSSHKey.swift` also converts unencrypted PKCS#8, PKCS#1 and SEC1 keys with BoringSSL's
borrowing DER cursors and the existing wiped OpenSSH writer. RSA uses BoringSSL's two-prime
private-key validation before reordering its integers for SSH. Swift Crypto derives Ed25519
and NIST EC public keys. BoringSSL matches named and explicit EC parameters against built-in
curves. For LibreSSL files that omit leading zero bytes, Citadel restores the scalar to the curve
width in wiped memory. RemoteFiles parses the converted file again before saving it.

`SSHAuthenticationMethod.rsaSHA2` offers SHA-512 then SHA-256, never SHA-1.
Citadel's older RSA implementation, which signs with SHA-1, is not vendored.
Its manifest now uses the local, pinned `../swift-nio-ssh` source because RSA SHA-2
needs distinct authentication and public-key-format identifiers (RFC 8332).
The manifest requires swift-crypto 5.1.1 up to, but not including, 5.3.0, where upstream requires 3.12.3
or later. Citadel imports `_CryptoExtras` and also `CCryptoBoringSSL`, an internal module of swift-crypto that no
version promises to keep usable. 5.1.1, 5.1.2 and 5.2.0 build unchanged; with 5.3.0 and 5.4.0 Citadel no longer
finds its functions (`cannot find 'CCryptoBoringSSL_EVP_sha512' in scope`). The app's manifest has the same limit.
Raising it means moving Citadel off that module first.
`SSHAuthenticationMethod.privateKey(username:privateKey:)` offers any `NIOSSHPrivateKey`; RemoteFiles uses it
for Secure Enclave P-256 identities, which NIOSSH signs with directly. It shares the private initialiser that
`rsaSHA2` uses, so the offer and its failures behave as for the other keys.
`SSHClientSettings` gains `onKeyExchangeAgreed` and `requiresPostQuantumKeyExchange`, which both client
configuration paths (`connect` and `addHandlers`, used for jump hosts) pass to NIOSSH's local
`keyExchangeAgreed` and `requirePostQuantumKeyExchange()`.
Generated Ed25519 identities, cipher/KDF limits and host-key defaults are unchanged.
Runtime `ssh-keygen` import/fingerprint tests and independent OpenSSH authentication
cover every supported curve, encrypted/unencrypted originals and RSA SHA-2 fallback.

### Decrypted key material is wiped

Upstream frees the decoded key file, the decrypted private section, the passphrase's hash and the derived
AES key and IV with their contents in place. `SecretMemory.swift` adds memory that is cleansed with
`OPENSSL_cleanse` before it is freed, as a `Data` whose deallocator does it, and `ByteBuffer.wipeStorage()`.
RemoteFiles uses it for its own copies too, so it is public.

- **`OpenSSHKey.swift`:** `OpenSSH.PrivateKey.init` wipes the container and the decrypted section by `defer`, so
  on every exit, for whatever key type reads them. A key type's `read(consuming:)` should take slices or read
  in place, because anything it copies out is its own to wipe. The derived key and IV are one wiped allocation
  passed as pointers. AES-CTR decrypts in place, not through a block on the stack.
- **Text:** the initialiser reads the key text without copying it, since a `String` can't be wiped, and skips all
  white space, where upstream removed only line feeds. The comment is checked and no longer kept. Each key type
  can also be read from a decoded container (`openSSHContainer`), so RemoteFiles decodes a stored key from bytes.
- **`makeSSHRepresentationData`** writes a generated key's file to wiped memory. `makeSSHRepresentation` returns
  the same text as a `String`.
- **`ModernIdentityKeys.swift`:** RSA components are read in place. The checks on p, q and iqmp use BoringSSL
  numbers, which are wiped when freed, in place of `BigUInt`. ECDSA scalars are padded in wiped memory.
- **`bcrypt-kdf.c`** also zeroes `sha2pass` and `sha2salt`, and `BCrypt.swift` hashes with a heap context, which
  BoringSSL cleanses, because `EVP_Digest` leaves one holding the passphrase on the stack.
  Every wipe in that file goes through `memset_s`. Upstream's `explicit_bzero` was a plain `memset`, and an
  optimised build dropped all of them, so this can't be seen in a Debug build or by `SecretWipingTests`.

Two Foundation and CryptoKit behaviours shape this. `Data` keeps 14 bytes or fewer inside its own value, so a
short secret is returned as a slice that does not start at zero, which stays in the wiped allocation. And a CryptoKit
key's `rawRepresentation` points into the key's own memory: it must not be wiped, and CryptoKit does that itself.
Accepted and refused files are unchanged for RemoteFiles; `SecretMemoryTests` compares base64 decoding with
Foundation's, and `SecretWipingTests` observes the wipes through a hook that only a Debug build has.

### Jump-host channel lifecycle

`SSHClient.jump(to:)` now calls `SSHClientSettings.onChannelCreated` before adding the nested
SSH handlers, matching direct connections. RemoteFiles tracks both the outer socket and the
forwarded child, so cancellation, deadline, failed destination trust and disconnect retire the
whole attempt. The direct-tcpip originator is a loopback placeholder with port zero; no local
listening port or agent forwarding is created. Both hop and destination retain their own
host-key validators and authentication methods.

### Bounded search command lifecycle

`SSHClient.executeBoundedCommand` exposes child-channel creation before the exec request,
so RemoteFiles can close only that channel on cancellation or deadline, including a late
channel-open completion. `TTYHandler`
bounds stdout and stderr together and closes the child on overflow; previously stderr was
unbounded and overflowing stdout left the channel open. The existing exit-status behavior
is retained. Isolated OpenSSH tests exercise both output streams, cancellation, deadlines,
and continued SFTP use over the same SSH connection. No PTY, agent forwarding, or remote
file upload is added.

`executeBoundedCommand` also takes `standardInput`, written to the command once the server has
taken the exec request. RemoteFiles sends the search helper's request that way, so the query and
folder are not in the server's process list. The channel's output side is left open, so a command
must not read to the end of its input.

### Read-only descriptor identity lookup

`SFTPClient.sendReadSymbolicLink` queues the existing SFTP READLINK request without waiting, like
`sendRealPath`, and requires one returned name. Its request enum wiring is added, and the dormant serializer is corrected
to emit READLINK (19), rather than SYMLINK (20). An OpenSSH regression verifies the raw
relative target. Server search uses it to require live directory descriptors and obtain the
SFTP process's mount namespace through its own procfs entries. No new SFTP write operations
or protocol extensions are introduced.

Because it doesn't wait, server search can look up the descriptors either side of the search root's OPEN
in one round trip.

### Streamed search output

`executeBoundedCommand` takes an optional `onOutput`. With it, `TTYHandler` hands standard output on
as it arrives instead of keeping it, so server search can show results before the helper finishes.
What it hands on still counts towards `maxResponseSize`, with stderr, and overflow still closes the
child channel. Without it, behaviour is unchanged.

### Uploads: pipelined writes and safe replacement

RemoteFiles uploads files and copies them between servers (`docs/TRANSFERS.md`). The client
retains the extension pairs received in `SSH_FXP_VERSION`. `SFTPClient.copyData` sends the
`copy-data` extended request with two handles on the same client, two offsets and a length,
and requires an OK status. RemoteFiles opts in for same-connection copies on servers advertising
version 1. The OpenSSH integration tests exercise multi-request copies, resume and streaming fallback.

`SFTPFile.sendWrite(_:at:)` queues one `SSH_FXP_WRITE` of the whole buffer and returns its future, like
`sendClose`. Upstream's `write` awaits each 32,000-byte slice before sending the next, which holds an
upload to one slice per round trip. RemoteFiles keeps a window of writes in flight and sizes each one
itself (32 KiB of data). `SFTPFile.sendSetAttributes(to:)` queues `SSH_FXP_FSETSTAT` the same way, so the
modification time goes out with the `CLOSE` that follows it. Both fail unless the status is `ok`.

`SFTPClient.setAttributes(at:to:)` exposes the existing path-based `SSH_FXP_SETSTAT` request
for an explicit permissions change and requires an OK status. RemoteFiles checks the canonical
parent, full path and link attributes before asking. SFTP v3 cannot make those checks and the
path-based change atomic.

`SFTPClient.sendPosixRename(at:to:)` sends `posix-rename@openssh.com` and `SFTPClient.hardLink(at:to:)` sends
`hardlink@openssh.com`, both `SSH_FXP_EXTENDED` requests naming two paths, through a new
`SFTPMessage.PosixRename` (whose `request` says which) and its serializer case. RemoteFiles names
an uploaded file with the hard link, which refuses an existing name in one step whatever the server's RENAME does, and replaces one, when asked, with the
rename. A server without either answers `SSH_FX_OP_UNSUPPORTED`, and RemoteFiles then looks and renames,
or moves the old file aside. The message parser still rejects extended packets.

`SSH_FXP_RENAME` is sent as version 3 defines it, the two paths and nothing after them. Upstream appends a
`flags` word, which belongs to version 5, though it only ever negotiates version 3. OpenSSH ignores the
extra word; a server that checks the length of each request, such as AsyncSSH's, answers
`SSH_FX_BAD_MESSAGE`, which stopped a file being named wherever the extensions above weren't used. The
message parser reads a rename with or without the word.
`SFTPClient.rename(at:to:flags:)` keeps its parameter and throws `unsupportedVersion(.v3)` for any flags
but zero, before sending anything: a plain rename must not pass for a flagged one.

`createDirectory`, `remove` and `rename` now require an `ok` status. The inbound handler passes `eof`
through as success, and upstream discarded the response, so a request that changes the server could
count an `eof` as done. RemoteFiles uses `createDirectory` for New Folder.

`SFTPMessage` gains `lstat` as a request the client can send, and `SFTPClient` gains `sendLinkAttributes`, `sendRemove`, `sendRemoveDirectory`, `sendRename`,
`sendPosixRename`, `sendOpenDirectory`, `sendReadDirectory` and `sendCloseDirectory`. Each queues one
request and returns its future without waiting, so that RemoteFiles can send many removals, renames and
directory reads in one round trip when deleting, moving and saving. `sendOpenFile` takes the attributes
for a file it creates, which gives a saved edit's hidden copy a private mode from its first byte.
`sendReadDirectory` rejects a `NAME` reply with no names, which would otherwise keep a caller reading for
as long as the server liked. `sendRemoveDirectory` requires an `ok` status like the calls above: upstream's
`rmdir` discarded the reply, so a directory the server refused to remove counted as removed.
`SFTPFileManagementIntegrationTests` exercises these against real OpenSSH.

Checked folder transfers use `sendLinkAttributes` on the listing channel in bounded groups when
`READDIR` omits the entry type or gives unrecognised type bits. This identifies links without
following them. The transfer keeps the listed size and modification time and fails the pass if
the type remains unknown. Each accepted page of a large `NAME` reply renews the idle deadline.

`SFTPUploadIntegrationTests` exercises all of these against real OpenSSH, including replacement with
`posix-rename` and, through a test switch, without it.

## Bytes after the private section

`OpenSSHKey.swift` refuses an `openssh-key-v1` container with anything after its private section. The app's
own container check already refused such a file.
