# Offline files and folders

[Documentation](README.md) · [RemoteFiles](../README.md)

Save files or complete folder trees on this device when you want to read them without a connection. Copies do not update automatically, and removing a copy never deletes the server original.

Use **Delete All** in Offline Files to remove every saved file and folder on this device. Confirming also cancels any offline save in progress. The server originals stay available.

<img src="screenshots/managed-features/ipad-offline-actions.png" width="720" alt="Offline Files on an 11-inch iPad in Dark Mode, showing the Delete All toolbar button and the blue Update and red Remove swipe actions">

## Save and open copies

- **Save a file:** Choose **Keep Offline** in its **Document actions** menu, or long-press a regular file in its folder. The app saves its original bytes and filename on this device. The save shows byte progress and a Cancel action; only one offline file or folder save runs at a time.

- **Save a folder:** Choose **Folder actions → Keep Folder Offline**, or long-press its row. Saving starts straight away and includes hidden files only when the folder’s **Show Hidden Files** is on; the saved folder’s footer records that choice. A save that would exceed a [limit](#storage-and-lifecycle) stops with a message naming it. The save covers all selected regular files, subfolders and empty directories. Symbolic links and special files are skipped and counted; links are never traversed. A saved file takes its own name on this device, so a file whose name can't name one here, such as a name containing a backslash (common in files copied from Windows), is skipped and counted too, rather than failing the folder. A folder whose name contains a backslash is saved like any other, since on the server a backslash is just part of a name. A folder whose name contains a control character, such as a line break, is skipped and counted with everything in it, since no saved path may hold one; choosing such a folder itself to save still fails. A listing entry that isn't one name inside its folder, such as a name holding a slash, still fails the whole save. Folders and files outside the connection’s starting folder can be saved too. A resolved link chosen explicitly as the root uses its canonical target, and the snapshot stays inside that folder.

Saved folders appear as folders in **Offline Files**. Open one to browse its saved hierarchy and preview or share individual originals entirely locally. Choose **Update Offline Folder** or **Remove Offline Folder** from its context menu, swipe actions, or **Saved folder actions**. Update repeats the original hidden-file choice and replaces the entire snapshot, including additions and deletions.

> **If an update fails:** A failed read, cancellation or limit never publishes a partial tree; the previous snapshot remains readable. A folder update is a complete local commit, not a point-in-time snapshot of a server being edited concurrently.

Individually pinned files and overlapping folder snapshots are independent copies. Removing a folder never removes an individually saved copy of the same file or another pinned folder. Members of a folder are updated/removed as a group. All copies count towards the shared storage/file limits; there is no automatic deduplication or synchronization.

Open **Offline Files** from the library, even without a connection. Each copy shows the connection label, original path, byte count and saved date. The offline reader identifies the copy as offline; it never silently substitutes saved bytes for an online reader. Copies survive app relaunch, disconnects, connection edits and connection deletion. Demo has its own separate offline library. Saved-file counts and actions update across open windows when a copy is added, refreshed or removed.

## Update or remove copies

Search **Offline Files** by saved filename, original path or connection name, including files inside saved folders. Swipe left or touch and hold a result to update or remove it; for a file inside a saved folder, these actions name the whole folder and removal asks for confirmation. If a live file fails to open, **Open Offline Copy** shows the saved date and opens the verified local version explicitly.

**Review Changes** lists the remote tree and estimates additions, removals and bytes to fetch. **Update Changed Files** lists again and can reuse a member with a matching byte path, size and modification time after checking its local digest. The first update of an older snapshot reads members with missing metadata. A same-size rewrite with the same timestamp can be missed. **Full Update** and the existing **Update Offline Folder** read every file. The previous snapshot remains available until the new manifest is committed.

Long-press a saved file (or swipe its row) to **Update Offline Copy** or **Remove Offline Copy**. Updating explicitly uses the network. It requires the saved connection to retain the same host, port, account, SSH key, starting folder and jump-host configuration; changing its display name is fine. If that route changed or was deleted, the old copy stays readable: save a new copy from the current connection. Removing a copy never deletes anything on the server. There is no automatic synchronization or background SSH transfer.

## Local previews and sharing

Markdown, UTF-8 text/code, static HTML/SVG, [certificates](CERTIFICATE_PREVIEWS.md), images, PDF, audio and video reuse the existing preview policies and native media controls. Text previews remain limited to 2 MiB, and [hide any private key they hold](PRIVATE_KEYS_IN_TEXT.md); images use bounded downsampling, and codec support depends on the device. Unsupported/binary files can still be saved and shared. **Share Original** shares the saved original bytes and filename, including files too large for a text preview.

Resolved links keep their selected filename for sharing and their canonical source format for previews.

Tapping a relative Markdown link opens an already saved document locally. Within a saved folder, sibling, nested and parent paths resolve from the source document’s saved directory and stay inside that same snapshot. Overlapping folders and individual copies never substitute for its members. Individually saved documents can link to other individually saved copies from the same connection and saved route (host, account, key, starting folder and jump host). These links still work after disconnect, relaunch or connection deletion. Paths decode percent escapes once and preserve Unicode filename bytes.

Same-document heading links (`#details`) and Markdown file links with a heading fragment (`notes.md#details`) reveal the heading. Back restores the previous reader’s position during navigation. Missing headings, unsaved/hidden/skipped targets, unsupported types, query strings and paths outside a saved folder show an alert and keep the current document. Absolute paths and unsafe URL schemes remain blocked. If an open source copy is updated or removed, reopen it from Offline Files before following file links; an older reader does not silently navigate into a replacement snapshot. Opening another document uses the latest committed local copy and verifies it through the normal lease checks. Following a link never saves a missing file or starts SFTP.

Markdown images remain readable placeholders. No SFTP resolver or remote image loader is given to the offline reader. Static HTML/SVG retain their resource blocking; media assets forbid external references. Explicitly tapped, policy-approved HTTP/HTTPS links may still open the browser. <a id="offline-reader"></a>
Saved text copies offer **Find** (in Source for HTML and SVG), **Rendered**/**Source** and **Headings** in the bottom bar, as in the connected reader. Tapping a saved image opens the full-screen zoom viewer, decoded from the reader's own lease; its Share exports display pixels, and **Share Original** keeps the original bytes. Backgrounding closes the viewer with the reader's lease.

Saved text and PDF copies use the connected reader's [reading history](READER.md), keyed by connection, path and a hash of the content. A copy whose bytes match the server version opens where you left either one, and a changed copy starts at the top. Positions save when you leave or background the reader. Demo copies write no history, and neither do copies whose connection was removed, since removing a connection deletes its history. Standalone images and media have no persisted reading history, though an open audio or video preview restores its paused timestamp in memory when returning from the background.

## Storage and lifecycle

- At most **100 files**, **128 MiB per file**, and **512 MiB of committed originals**. Receive-time and actual-file checks enforce the byte limits, including unknown or stale server size metadata. Files are not evicted automatically.
- At most **32 saved folder snapshots**. Each traversal is bounded to **16 levels**, **256 directories**, **10,000 entries** and **10 minutes**. Reaching any limit fails the save; the UI does not present a truncated folder as complete. Regular-file read failures also fail the save, while the explicit hidden/link/special-file exclusions are shown in the saved folder.
- **Installing an earlier build:** builds made before #112 (11 November 2026) can't read a library holding a saved folder whose path, or one of whose subfolders, contains a backslash. TestFlight lets testers install an earlier build. In such a build, **Offline Files** says the library could not be read, for every saved file and folder, not only that folder. Nothing is deleted or changed, and the current build reads the whole library again. Remove that folder first to keep offline copies available in an earlier build. A saved search index holding such a path is shown there as damaged, that index alone.
- Copies live under Application Support in `Offline-v1`, outside disposable preview caches. The directory is excluded from backups, uses owner-only permissions, and requests iOS **Complete** file protection on directories, originals and the index. These are device-local copies, not iCloud/Files synchronization. Protection while locked requires physical-device acceptance; a simulator is not proof of Data Protection behavior. On a physical iPad the index and saved originals could not be read from the app's container while the iPad was locked, and could once it was unlocked ([18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)).
- A download must finish and validate before publication. Saving or updating a copy, like each file of a folder save, fails after 60 seconds without receiving bytes, as a managed download does, so a stalled transfer explains itself in about a minute; a copy's transfer still ends after 180 seconds in all, while a folder's file may take longer as long as bytes keep arriving. It uses canonical connection-root confinement, rechecks stable root/target paths after opening, and reads metadata from the open handle. Because portable SFTP v3 has no atomic descriptor-relative no-follow open, a namespace controlled by a concurrent adversary still requires a server-side jail or immutable root. Atomic index replacement publishes a complete file; failure, cancellation or interruption leaves the last committed copy intact. Backgrounding and disconnect cancel saves and drain their private transfer output. A cancelled future-backed transport keeps its slot until it actually stops. A busy request from another window returns without waiting for that drain; local quota, storage and concurrency errors do not mark a healthy SSH connection disconnected.
- Folder downloads pin the originally selected canonical root and file paths; a detected redirect fails the snapshot instead of following it. A folder's files share one SFTP channel of their own, opened for the save and closed when it ends, and up to 16 transfer at once. Each still makes every check it made alone, in the same order. The walk skips symbolic links without looking up their targets, including in folders listed ahead. Only network downloads listed at 1 MiB or less overlap, with at most 4 MiB of reads outstanding between them, so browsing waits behind no more than it does during one download; larger files and files of unknown size transfer alone. Files are committed in the folder's order against the limits they would have had one at a time, so the outcome, including which error is reported, is the same. A file that grew past its share since it was listed is transferred again alone. During an incremental update, checking the fingerprint of a local copy can overlap downloads even for a large file. The check reserves that file’s exact size against the storage budget. If the bytes are missing or damaged the file downloads alone in its turn. Traversal has its own requests so cancellation cannot cancel a coalesced foreground folder load. Unpublished originals remain private until every member is complete and validated; one atomic index replacement commits the tree. Interrupted staging is discarded at startup. Quotas include existing standalone files and other saved folders, while allowing the old snapshot to coexist temporarily with its replacement.
- Each copy stores a SHA-256 digest. Opening verifies regular-file type, size and digest before producing a local lease. The lease also retains the saved date and filename of those exact bytes across a concurrent refresh. The index is capped at 2 MiB before publication; a corrupt index fails closed and preserves existing files rather than silently resetting the library. Recognized abandoned transfer/lease output is cleaned when the store starts.
- Following a document link preserves the covered reader’s position and Back history while releasing its protected preview resources and stopping playback. Backgrounding also releases previews while preserving navigation. Only the visible reader reopens on foreground; Back verifies and leases the saved file again before restoring its position. Neither action reconnects or resumes playback automatically.
- Up to four live local leases keep open previews and shares valid while a pin is updated or removed. Covered readers in Back history do not consume these slots, so repeatedly following saved document links does not accumulate leases. Share Original retains a lease only after it is tapped, and an in-progress share keeps its file through share-service completion, including when the reader closes. Temporary disk overhead is bounded separately: one in-progress replacement and up to four leased prior versions can coexist with committed originals. Native playback can retain its existing bounded local playback copy until stopped. Uninstalling the app removes its offline library.

## Verification

Physical-device locked-file protection and real-server/network-loss acceptance remain separate from simulator results; see the [18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session) for locked-file protection.

## Simulator examples

| iPhone library | iPhone saved reader | iPad saved reader |
| --- | --- | --- |
| <img src="screenshots/offline/iphone-library.png" width="220" alt="Offline library with a dated saved copy"> | <img src="screenshots/offline/iphone-reader.png" width="220" alt="Saved Markdown reader on iPhone"> | <img src="screenshots/offline/ipad-reader.png" width="320" alt="Saved Markdown reader in an iPad sheet"> |

Synthetic Demo files only; screenshots do not establish physical-device acceptance.

### Saved folder snapshots

| iPhone saved hierarchy | iPhone nested offline reader | iPad nested offline reader |
| --- | --- | --- |
| <img src="screenshots/offline-folders/iphone-folder.png" width="220" alt="Saved Reports folder with a 2026 subfolder and Markdown files"> | <img src="screenshots/offline-folders/iphone-reader.png" width="220" alt="A nested Quarterly review opened from the saved folder after disconnect"> | <img src="screenshots/offline-folders/ipad-reader.png" width="300" alt="Nested saved document in the iPad offline library sheet"> |

### Links between saved documents

Following `Heading notes.md#details` from another saved document after disconnect:

| iPhone linked heading | iPad linked heading |
| --- | --- |
| <img src="screenshots/offline-folders/iphone-link.png" width="220" alt="Offline Heading notes reader revealing the linked Details heading on iPhone"> | <img src="screenshots/offline-folders/ipad-link.png" width="300" alt="Offline Details heading reached through a saved document link in the iPad sheet"> |

### Find, Headings and image zoom

From the demo UI journeys after disconnecting:

| Find in a saved copy | Headings | Saved image zoomed |
| --- | --- | --- |
| <img src="screenshots/offline-reader/iphone-find.png" width="220" alt="Find bar in an offline Markdown copy highlighting Reading marker 26, 1 of 1"> | <img src="screenshots/offline-reader/iphone-headings.png" width="220" alt="Headings sheet listing the saved document's headings"> | <img src="screenshots/offline-reader/iphone-image-zoom.png" width="220" alt="Full-screen viewer zoomed into a saved image, with Done and Share"> |
