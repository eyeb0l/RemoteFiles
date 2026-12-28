# RemoteFiles roadmap

RemoteFiles is an SFTP browser: browsing is read-only, and uploads, copies between servers, renames, moves, deletions and edits are explicit. This page lists possibilities and outstanding checks, not a release schedule. The [guides](docs/README.md) describe what is available.

## Acceptance still needed

Automated and Simulator results do not establish behavior on every physical device or server. Still unchecked are use away from home and a production bastion. The [manual acceptance guide](docs/MANUAL_ACCEPTANCE.md) has the steps, and the [acceptance record](docs/REAL_SERVER_ACCEPTANCE.md) what has passed on the iPhone and iPad and the smaller gaps.

Citadel is maintained locally with its cancellation and safety fixes. Upstream review
does not block RemoteFiles; see [its provenance and upstream status](Vendor/Citadel/UPSTREAM.md#upstream-status).

## Improvements under consideration

- More verified private-key protection formats, post-quantum identities, and security keys such as a YubiKey (`sk-` identities). OpenSSH's only post-quantum identity, `ssh-mldsa44-ed25519`, is enabled from 10.6 (October 2026), whose keys replace those of the experimental `@openssh.com` version in 10.4 and 10.5. A [prototype](https://github.com/eyeb0l/RemoteFiles/tree/prototype/composite-pq-signin) that imports one and signs in with it is kept on its own branch; shipping it waits for wider server support, a settled specification (its draft was replaced in 2026) and a security review. OpenSSH RSA/ECDSA imports, optional biometric unlock and [Secure Enclave keys](docs/KEY_SUPPORT.md#secure-enclave-keys) are already available; see [key support](docs/KEY_SUPPORT.md).
- Physical-device layout and memory acceptance of reading history. Layout-independent text/block anchors cover Markdown, Source (including plain text) and static HTML; remote and offline PDFs save their page position; offline copies share the connected reader's history; inactive reader-content eviction is implemented. Standalone images fit their view and have no position to save. See [reader behavior](docs/READER.md).
- Updating saved search indexes while the app is closed. Indexes set to **Update Automatically** update only while the app is open and connected; see [folder search](docs/FOLDER_BROWSING.md#updating-automatically).
- Offline synchronization, File Provider, multiple jump hops, other protocols such as FTP/FTPS, optional terminal handoff, deeper Tailscale onboarding and additional iPad multiwindow workflows. Keyboard shortcuts, arrow-key selection in folder lists and Escape to close Find are available; see [iPad workspace](docs/IPAD.md#keyboard-shortcuts).
- Physical-device acceptance of multi-gigabyte downloads and of resuming after iOS ends a background transfer. Managed downloads continue interrupted files from their received bytes while the remote file is unchanged; on the iPhone this [passed](docs/REAL_SERVER_ACCEPTANCE.md#2-november-2026-download-resume) after Airplane Mode and a force quit. See [downloads](docs/DOWNLOADS.md#resuming-interrupted-downloads).

## Remote editing

[Uploads and copies between servers](docs/TRANSFERS.md) are available: each is asked for, written under a partial name until complete, and never replaces a file without an answer. So are [renaming, moving and deleting files and folders, and editing text files in place](docs/FILE_MANAGEMENT.md): a deletion asks first, and a saved edit checks that the server's copy is still the one that was opened.

Uploading or copying a whole folder, renaming or moving from the reader, a trash or undo for deletions, and moves between file systems on one server are not included. Remote browsing does not write files. The separately confirmed [public-key installation](docs/PUBLIC_KEY_INSTALLATION.md) feature can update `authorized_keys` on a compatible server.

A VPN, companion Mac service, accounts, analytics, monetisation, backend and App Store release preparation are outside this preview.
