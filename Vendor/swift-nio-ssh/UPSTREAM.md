# SwiftNIO SSH provenance

Vendored from https://github.com/Wellz26/swift-nio-ssh at pinned revision
`d88989f3d3bb1dfb2a38ce4af598afbf7fc3095c`. Original license and notices are retained.
The NIOSSH library target is included, with `CNIOSSHSntrup761` added here; examples, upstream tests, the documentation catalogue and its plugin are omitted. Trailing whitespace is normalized for repository checks.

## Where the pinned revision comes from

Checked 14 November 2026 against the three repositories.

- The pinned revision was committed on 12 September 2026 and first vendored here on 21 October 2026.
  It is a personal fork of https://github.com/Joannis/swift-nio-ssh (branch `citadel2`, kept by
  Citadel's author), which is a fork of https://github.com/apple/swift-nio-ssh.
- It is three commits ahead of `citadel2` at `c997b6b` (16 September 2025): a NIO product dependency
  for Mac Catalyst, and "Don't send a window adjust after a locally-initiated close" with its merge.
- The last commit it shares with Apple's `main` is `b0591e4`, release **0.4.0** (21 April 2022). The
  fork has 78 commits since then. They add custom transport protection, key-exchange and public-key
  types, certificate authentication, username and public-key accessors, and platform support.
- Apple's `main` has 94 commits since 0.4.0 (release 0.15.1 at the time of checking). By patch
  identity, 88 of them have no equivalent in the fork; the newest that has one is #134 (6 February
  2023). So this package does not track Apple's releases, and a fix made there arrives here only if
  someone ports it.

### Apple fixes the fork lacks

| Apple change | What it fixes | Here |
|---|---|---|
| Advisory fix merged 15 July 2026 (`31cdc3c`) | An ECDSA signature scalar wider than the curve wrote out of bounds on the stack, before authentication | Covered by the local scalar validation described below, which predates it |
| #153, July 2023 | Lines a server sends before its version string entered the key-exchange hash | Fixed locally, below |
| #244, July 2026 | Limits on the version banner, preamble and packet sizes | The fork caps the version and preamble at 4,096 bytes and checks packet lengths against the maximum packet size; local hardening is below |
| #238, June 2026 | A bare line feed as the first byte crashed a server | Server role only, and the fork's parser has no such index |
| #245 and #247, July 2026 | Configurable maximum packet size; a limit on client authentication attempts | The fork takes the packet size as a protocol option; the other is server-side |
| #143, April 2023 | A window update sent after a local close | The fork carries its own change of 12 September 2026 |
| #150, June 2023 | Space reserved in a buffer by moving the writer index | The local SSH string and packet header writers grow the buffer before writing their placeholders |
| Sendable and strict-concurrency adoption, 2023 to 2025 | Compile-time checking | Not included |

Neither Apple's `main` (0.15.3 on 2 December 2026) nor the pinned fork implements strict key
exchange. The local implementation is described below. `OfferedAlgorithmsTests` pins the offered ciphers
to AES-256-GCM, AES-128-GCM and OpenSSH ChaCha20-Poly1305 in that order.

### Checking the local changes

Every difference from the fork at the pinned revision is described below. To list them:

```sh
git clone https://github.com/Wellz26/swift-nio-ssh fork && git -C fork checkout d88989f3d3bb1dfb2a38ce4af598afbf7fc3095c
git diff --no-index --ignore-space-at-eol --stat fork/Sources/NIOSSH Vendor/swift-nio-ssh/Sources/NIOSSH
```

The pinned commit exists only in that personal fork. If it disappears, start from `citadel2` at
`c997b6b` and the three commits listed above.

## Local changes

RFC 4256 keyboard-interactive authentication adds the method offer, information requests
and responses in SSHMessages and KeyboardInteractive, and asynchronous client and server
rounds in the authentication and connection state machines. Method 60 shares a number with
PK_OK. Its payload shape and the outstanding authentication method distinguish the two.
Each round allows eight fields and 2,048 UTF-8 bytes per string. The response count must match.
The client delegate receives partial success separately from the remaining methods, so an
accepted first factor can lead to another. See KeyboardInteractiveWireTests and SessionAuthenticationTests.

Their tests are in the app's `Tests/RemoteFilesCoreTests`, which CI runs; this package has no test target.

Local fix: `NIOSSHHandler` holds application writes while a rekey is waiting for local
`NEWKEYS`. The queue is bounded by message count and payload size. It drains in order after
the outbound keys change. Peer channel closure discards that channel’s unsent writes while
preserving its close acknowledgement and the other channels’ order. The composite SSH string
writer grows the buffer for its length placeholder, following Apple's #150, so payload sizing
can serialise channel requests safely. `RekeyWriteQueueTests` covers a peer closing its channel during a
rekey, and `SFTPIntegrationTests` an SFTP request crossing a server-initiated rekey.

Local change: custom public keys expose a defaulted `authenticationAlgorithm` distinct from
`publicKeyPrefix`. Client user-authentication payloads and requests use it while the public-key
blob and fingerprint keep their original encoding. This permits RFC 8332 RSA SHA-2 authentication
with `ssh-rsa` public keys. Built-in keys keep their existing algorithm. No host-key negotiation,
legacy RSA verification or algorithm defaults are changed. Regression coverage includes an
independent OpenSSH server with SHA-1 RSA authentication explicitly disabled.

Local addition: `ChaCha20Poly1305OpenSSHTransportProtection` follows OpenSSH's
[packet format](https://github.com/openssh/openssh-portable/blob/V_9_6_P1/PROTOCOL.chacha20poly1305)
and [key order](https://github.com/openssh/openssh-portable/blob/V_9_6_P1/cipher-chachapoly.c).
The first 32 bytes key the payload and one-time Poly1305 key, the second 32 the packet length.
The parser supplies its receive sequence to `decryptFirstBlock`, which now returns the length
without overwriting its ciphertext. The tag covers both ciphertexts and is checked before payload
decryption. Negotiation ignores the separate MAC lists for AEAD and requires strict key exchange
for ChaCha20-Poly1305, including when switching ciphers on rekey. Sequence wrap under the same
key is refused. Both classical and hybrid exchanges now share [RFC 4253 §7.2](https://www.rfc-editor.org/rfc/rfc4253#section-7.2)
key expansion to derive all 64 bytes even with SHA-256 and SHA-384.

The manifest follows Citadel's swift-crypto range (5.1.1 up to, excluding, 5.3.0). Its
`CryptoExtras` product makes `CCryptoBoringSSL` available for raw ChaCha20, Poly1305,
constant-time comparison and clearing temporary key buffers. CryptoKit's combined ChaChaPoly
uses a different authentication format. `ChaCha20Poly1305TransportTests` checks an independent
wire vector and packet failures. `SFTPIntegrationTests` checks OpenSSH transfers and rekeys.

Local security hardening validates encrypted packet-length arithmetic before sizing a read,
rejects a peer channel maximum packet size of zero while preserving small nonzero values, and
validates ECDSA signature mpints as canonical positive, nonzero, curve-width-bounded integers
before copying them into fixed-width storage. `SecurityBoundaryTests` covers these untrusted wire-format
boundaries.

Local security hardening also bounds what the packet parser buffers. `SSHPacketParser.append`,
and `bufferInboundData` above it, now throw a protocol violation once the bytes left over from
parsing exceed the maximum packet size plus 1,024 bytes. Parsing leaves at most one incomplete
packet, so more than that is data nothing is consuming: upstream kept a packet that failed to
decrypt, retried it on every read and appended each read behind it without limit.
`NIOSSHHandler.channelRead` reports the error as it reports a parsing error. `SecurityBoundaryTests`
covers the bound.

The version parser returns the server's identification string alone. A server may send other
lines before it (RFC 4253, section 4.2), and the string goes into the key-exchange hash; the fork
returned those lines with it, so the host's signature never verified and such a server could not
be reached (`NIOSSHError.invalidExchangeHashSignature`). Apple fixed this in July 2023 (#153), after
the fork diverged. `SFTPDirectoryReadTests.testLinesBeforeTheServersVersionStringDoNotBreakKeyExchange`
covers it.

Local addition: the post-quantum hybrid key exchanges `mlkem768x25519-sha256`
(draft-ietf-sshm-mlkem-hybrid-kex) and `sntrup761x25519-sha512`, also offered as
`sntrup761x25519-sha512@openssh.com` (draft-josefsson-ntruprime-ssh). Neither the fork nor Apple's
`main` has them. `Key Exchange/HybridKeyExchange.swift` implements both as `HybridKeyExchange`,
generic over the KEM; `Key Exchange/HybridKEMs.swift` adapts CryptoKit's ML-KEM-768 (macOS 26, iOS 26
and the matching releases of other platforms; left out elsewhere) and the vendored sntrup761 (Apple
platforms only). `SSHKeyExchangeStateMachine.bundledKeyExchangeImplementations` lists them first, in
that order, which makes them the client's first offers; the order of the elliptic-curve exchanges after
them is unchanged. Unlike those, they hash the shared secret as an SSH `string`, not an `mpint`, in the
exchange hash and in key derivation, and they reject an all-zero X25519 secret. Only the negotiated
exchange generates a key. The hybrids change neither the state machine nor the message formats: they reuse
message numbers 30 and 31 and their single-string payloads. `HybridKeyExchangeTests` and
`SFTPIntegrationTests` cover them; see [key exchange](../../docs/KEY_SUPPORT.md#key-exchange).

Local addition: reporting and requiring the key exchange. `SSHClientConfiguration.keyExchangeAgreed` is
called on the event loop with the name of each key exchange the client agrees, from
`SSHKeyExchangeStateMachine.exchangerForAlgorithm`, at the start and at any re-key.
`SSHClientConfiguration.requirePostQuantumKeyExchange()` keeps only the exchanges marked
`PostQuantumKeyExchange`, which `HybridKeyExchange` is. When negotiation finds no key exchange in common,
`negotiatedKeyExchangeAlgorithm` now throws `keyExchangeNegotiationFailure` with a diagnostic saying so,
which `NIOSSHError.isMissingCommonKeyExchangeAlgorithm` reports. A shared key exchange without a shared host
key, and cipher or MAC mismatches, throw the same error type as before without it. Nothing changes for code
that sets neither property. `SFTPIntegrationTests` and `OfferedAlgorithmsTests` cover these through the app;
see [seeing and requiring it](../../docs/KEY_SUPPORT.md#seeing-and-requiring-it).

Local addition: `NIOSSHHandler.sendKeepAlive()` sends the global request `keepalive@openssh.com`, asking for a
reply, as OpenSSH's `ServerAliveInterval` does. Nothing sends it periodically; the app asks once when a read has
gone unanswered ([when](../../docs/SSH_TRANSPORT.md#silent-connections)). A server that doesn't know the request must refuse it, which is as
good an answer. `SilentConnectionSFTPIntegrationTests` covers it.

Local addition: strict key exchange follows the initial proposal and directional `NEWKEYS` rules in
[draft-ietf-sshm-strict-kex-03](https://datatracker.ietf.org/doc/html/draft-ietf-sshm-strict-kex-03#section-3).
The key-exchange state machine adds both role-specific marker families to the initial transcript.
After a matching offer, the parser checks that the peer's first binary packet was `KEXINIT`.
The parser and serializer enforce the initial packet allowlist and reset their own packet sequence
when applying new protection after each `NEWKEYS`, including on rekey. The packet parser handles a
wrong optimistic guess before method decoding and retains the receive sequence for `UNIMPLEMENTED`
replies to unrecognised packet types. When the peer switches first, those replies wait for local
`NEWKEYS` in a bounded buffer. `StrictKeyExchangeTests` observes both sequence counters
through an AES-GCM recorder, and `SFTPIntegrationTests` forces an independent OpenSSH rekey.

## `CNIOSSHSntrup761`

`Sources/CNIOSSHSntrup761/sntrup761.c` is OpenSSH's file, unchanged, from
https://github.com/openssh/openssh-portable at tag `V_10_6_P2`, commit
`d449e662b6b8b8cb20e852d8084c269af1c5e8f1` (SHA-256 of the file
`61560b7d7f0a6749090ebe807321baab5bfe7d69a861ff28e65b1b459b6549b0`; `$OpenBSD: sntrup761.c,v 1.9`). It is
in the public domain (Bernstein, Chuengsatiansup, Lange and van Vredendaal). OpenSSH's `sntrup761.sh`
generated it from SUPERCOP 20240808's `crypto_kem/sntrup761/compact` and constant-time integer and
sorting code, with 64-bit intermediates in `crypto_int32_minmax` so it needs no `-fwrapv`.

The other files are local glue in place of OpenSSH's headers:

- `includes.h` enables the code on Apple platforms only and requests `memset_s`.
- `crypto_api.h` supplies the integer types, `randombytes` and `small_random32` from `arc4random` as
  OpenSSH does, SHA-512 from CommonCrypto, `explicit_bzero` as `memset_s`, and prefixes the exported
  names with `nio_ssh_sntrup761_`. Built for arm64 and x86_64, the object exports only the three KEM
  functions.
- `optblocker.c` defines the three zero-valued `volatile` optimisation blockers, which OpenSSH defines in
  `kexsntrup761x25519.c`.
- `include/CNIOSSHSntrup761.h` declares the KEM functions and sizes for Swift.

Xcode's default `-Wshorten-64-to-32` reports seven narrowing conversions in `sntrup761.c` (lines 544,
1070, 1592, 1605, 1725, 1728 and 2133 at this revision). Each value fits: four are bit counts of at most 64,
two are quotients bounded below 2^32 by construction, and one is a 0 or -1 mask. They are left as upstream
has them rather than silenced with an unsafe compiler flag.

To check the file against upstream:

```sh
curl -fsSL https://raw.githubusercontent.com/openssh/openssh-portable/d449e662b6b8b8cb20e852d8084c269af1c5e8f1/sntrup761.c | shasum -a 256
```

To update it, take the file from a newer OpenSSH release unchanged, record its commit and checksum here,
and run the sntrup761 tests in `HybridKeyExchangeTests` and `SFTPIntegrationTests`.
