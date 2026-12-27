# RemoteFiles roadmap

RemoteFiles is an SFTP browser: browsing is read-only, and uploads, copies between servers, renames, moves, deletions and edits are explicit. This page separates work that remains to be done from features already available. It is a list of possibilities and outstanding checks, not a release schedule.

<a id="after-the-first-real-usage-session"></a>
## Acceptance still needed

Automated and Simulator results do not establish behavior on every physical device or server. Remaining checks include off-site cellular use, Instruments profiling, file protection while locked, physical iPad windowing, a production bastion, and a changed server key. Network interruption, Wi-Fi/cellular handoff, accessibility, downloads, keys and offline use otherwise [passed on the iPhone](docs/REAL_SERVER_ACCEPTANCE.md#31-october-2026-iphone-session) on 31 October 2026, which also found transfers that don't notice a dead network and an offline link limit. The [manual acceptance guide](docs/MANUAL_ACCEPTANCE.md) and [dated status record](PREVIEW_STATUS.md) provide context and distinguish completed checks from outstanding ones.

Complete iPad acceptance of relative Markdown links and restoring reading position; on the iPhone these and Save Original to Files passed. [Document links](docs/DOCUMENT_LINKS.md) and [original export](docs/ORIGINAL_EXPORT.md) describe the implementation and recorded checks. Image Share exports display pixels; Save Original to Files preserves the original bytes.

<a id="implemented-navigation-and-routing"></a>
<a id="later-possibilities"></a>
Citadel is maintained locally with its cancellation and safety fixes. Upstream review
does not block RemoteFiles; see [its provenance and upstream status](Vendor/Citadel/UPSTREAM.md#upstream-status).

## Improvements under consideration

- More verified private-key protection formats, post-quantum identities, and security keys such as a YubiKey (`sk-` identities). OpenSSH's only post-quantum identity, `ssh-mldsa44-ed25519`, is enabled from 10.6 (October 2026), whose keys replace those of the experimental `@openssh.com` version in 10.4 and 10.5. A [prototype](https://github.com/eyeb0l/RemoteFiles/tree/prototype/composite-pq-signin) that imports one and signs in with it is kept on its own branch; shipping it waits for wider server support, a settled specification (its draft was replaced in 2026) and a security review. OpenSSH RSA/ECDSA imports, optional biometric unlock and [Secure Enclave keys](docs/KEY_SUPPORT.md#secure-enclave-keys) are already available; see [key support](docs/KEY_SUPPORT.md).
- Physical-device layout and memory acceptance of reading history. Layout-independent text/block anchors cover Markdown, Source (including plain text) and static HTML; remote and offline PDFs save their page position; offline copies share the connected reader's history; inactive reader-content eviction is implemented. Standalone images fit their view and have no position to save. See [reader behavior](docs/READER.md).
- Updating saved search indexes while the app is closed. Indexes set to **Update Automatically** update only while the app is open and connected; see [folder search](docs/FOLDER_BROWSING.md#updating-automatically).
- Offline synchronization, File Provider, multiple jump hops, other protocols such as FTP/FTPS, optional terminal handoff, deeper Tailscale onboarding and additional iPad multiwindow workflows. Keyboard shortcuts, arrow-key selection in folder lists and Escape to close Find are available; see [iPad workspace](docs/IPAD.md#keyboard-shortcuts).
- Physical-device acceptance of multi-gigabyte downloads and of resuming after iOS ends a background transfer. Managed downloads continue interrupted files from their received bytes while the remote file is unchanged; on the iPhone this [passed](docs/REAL_SERVER_ACCEPTANCE.md#2-november-2026-download-resume) after Airplane Mode and a force quit. See [downloads](docs/DOWNLOADS.md#resuming-interrupted-downloads).

<a id="separate-write-capable-iteration"></a>
## Newly implemented

- Long Markdown documents of 60- to 140-line syntax-highlighted code listings now scroll and land as cheaply as prose: verified by hand on an iPhone 17 Pro in a Release build (11.7–12.2 ms median / 31.0–36.5 ms max landing turns with zero turns ≥ 40 ms across 87 code-listing flicks, against 26.6 ms median / 32.5 ms max for prose and the previous 41 + 71 ms double-frame landings). See [code listings follow-up](docs/READER_PERFORMANCE.md#follow-up-code-listings-as-cheap-as-prose-6-december-2026).
- Connection Details shows whether an open connection's key exchange is post-quantum, and Require Post-Quantum Key Exchange refuses servers without one. See [seeing and requiring it](docs/KEY_SUPPORT.md#seeing-and-requiring-it).
- Secure Enclave keys: an ECDSA P-256 key created in the device's Secure Enclave, which can't be exported, optionally confirmed with Face ID, Touch ID or the passcode before use. See [Secure Enclave keys](docs/KEY_SUPPORT.md#secure-enclave-keys).
- Post-quantum key exchange: connections offer `mlkem768x25519-sha256` first, then `sntrup761x25519-sha512`, which OpenSSH servers from 8.5 agree on, so a session recorded now can't be decrypted later by a quantum computer alone. See [key exchange](docs/KEY_SUPPORT.md#key-exchange).
- Uploads, and copies from one server to another, with a taken name always asked about and interrupted transfers continued from the bytes the server kept. See [uploads and copies](docs/TRANSFERS.md).
- Several servers stay connected at once, each where it was left, so switching between them in the iPad library is immediate. See [iPad workspace](docs/IPAD.md#several-servers-at-once).
- Downloads accept files up to 16 GiB and hold up to 64 GiB in total, always leaving 1 GiB of device storage free. See [downloads](docs/DOWNLOADS.md).
- **Update Automatically** keeps a saved search index current: opening its folder updates it in the background, while the app is open and connected, once it is more than 15 minutes old. See [folder search](docs/FOLDER_BROWSING.md#updating-automatically).
- **Update Index** refreshes a saved search index by reading only new files and files whose size or modification date changed, and drops removed files. See [folder search](docs/FOLDER_BROWSING.md#updating-an-index).
- Retry continues interrupted downloads from the bytes already received when the remote file's size, modification time and final received bytes are unchanged. See [downloads](docs/DOWNLOADS.md#resuming-interrupted-downloads).
- Offline copies have Find, Headings, the image zoom viewer and shared reading positions for text and PDFs. See [offline files](docs/OFFLINE_FILES.md#offline-reader).
- PDF search results open at their matching page, and remote PDFs remember their page position. See [reader behavior](docs/READER.md) and [folder search](docs/FOLDER_BROWSING.md).
- Private-key export through Files, with device authentication and a separate confirmation; imported encryption is preserved. See [key support](docs/KEY_SUPPORT.md).
- Opt-in public-key installation while saving a direct connection, using the existing reviewed installer. See [public-key installation](docs/PUBLIC_KEY_INSTALLATION.md).
- Locally rendered Mermaid, mathematical notation and static HTML inside Markdown. Standalone HTML keeps its [static preview](docs/HTML_PREVIEWS.md).
- Native [certificate previews](docs/CERTIFICATE_PREVIEWS.md) that never show a private key, and don't claim a certificate is trusted.
- A persistent [download queue](docs/DOWNLOADS.md) with progress, cancellation, retry and Files export, plus system-managed continuation of active SSH transfers in the background.

These features still need physical-device acceptance; see [the dated status record](PREVIEW_STATUS.md) for validation.

## Remote editing

[Uploads and copies between servers](docs/TRANSFERS.md) are available: each is asked for, written under a partial name until complete, and never replaces a file without an answer. So are [renaming, moving and deleting files and folders, and editing text files in place](docs/FILE_MANAGEMENT.md): a deletion asks first, and a saved edit checks that the server's copy is still the one that was opened. Uploading or copying a whole folder, choosing several files to copy at once and new folders are not.

The editor always wraps lines and has no line numbers; renaming or moving from the reader, a trash or undo for deletions, and moves between file systems on one server are not included. Remote browsing does not write files. The separately confirmed [public-key installation](docs/PUBLIC_KEY_INSTALLATION.md) feature can update `authorized_keys` on a compatible server.

A VPN, companion Mac service, accounts, analytics, monetisation, backend and App Store release preparation are outside this preview.
