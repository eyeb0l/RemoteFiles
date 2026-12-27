# Remote Markdown images

Markdown image resources now use the document's existing authenticated SSH transport.
The renderer requests a resource through `RemoteResourceResolving`; it never opens
image URLs through URLSession or a web view, and the vendored Textual can't load anything.

`RemoteDocumentLocation` includes the complete connection profile and remote document
path. For `/Users/iris/wardrobe/data/ui-audit-2026-09-21/audit.md`, all of these resolve
to the same resource:

- `01-wardrobe-before.png`
- `./01-wardrobe-before.png`
- `images/../01-wardrobe-before.png`
- `/Users/iris/wardrobe/data/ui-audit-2026-09-21/01-wardrobe-before.png`

Nested paths such as `images/foo.png` and percent-encoded Unicode/spaces work.
Absolute **remote** paths are supported inside the same directory tree because the
existing audit uses them. They never mean files on the phone.

## Resource boundary

Automatic image access is deliberately narrower than manually browsing the account:
the document's directory and its descendants. Parent traversal out of that tree,
network-path URLs, URL schemes (including HTTP, file and data), query/fragment
references, control characters and backslashes are rejected before transport.
Percent escapes are decoded exactly once. SFTP REALPATH canonicalizes both the root
and target; symlinks escaping the canonical root are rejected before opening bytes.

This is a client resource policy on a trusted SSH server, not a server-side filesystem
jail or protection against a malicious server changing paths during an operation.
Manually browsing other account-readable folders remains allowed. Linked local
Markdown documents are not implemented yet; they can use this same resolver/address
model in a later navigation change.

## Loading and cache policy

Images appear on their own rows and load as they approach the viewport. Repeated references share a transfer. Leaving the document cancels its requests.

- Source bytes stream to disk in order from up to sixteen pipelined 64 KiB reads, with a **128 MiB** per-file
  receive-time limit (also checked against FSTAT). A resource operation allows up to
  180 seconds; existing text operation deadlines are unchanged.
- The size and age limits below are applied when something new is fetched and at launch. The whole cache is removed when a host's trust is reset or a connection is deleted.
- Disk cache: **256 MiB** completed-file LRU, **5-minute** freshness, **24-hour** retention
  cleanup on insertion. Each cached file records the remote size and modification time it was
  downloaded at. After the freshness window, one metadata request revalidates it: a match whose
  canonical path stays inside the document folder reuses the bytes; anything else downloads
  again with the full boundary check. SFTP times have one-second resolution, so document
  **Refresh** still invalidates and re-downloads its images. At most two bounded partial transfers add up to 256 MiB transient
  disk usage. The cache directory is revalidated as a real directory with mode `0700`,
  backup exclusion and complete iOS file protection before every hit or transfer.
  Failed or cancelled transfers leave no reusable image. Reuse is scoped to the account, route, document root and verified host keys, including the jump host. Withdrawing trust prevents another window from serving an image fetched under the old key.
- Decoded image cache: **32 MiB** explicit LRU. Rows/viewer also retain their currently
  displayed thumbnail. Memory warnings clear the decoded LRU along with document/folder caches. Background/disconnect clears decoded caches and cancels flights.
- ImageIO downsamples from the disk URL, disables full-source caching, and decodes away
  from MainActor. Two decodes can run at once. A waiting full-screen request gets
  the next free slot ahead of queued thumbnails. Inline thumbnails have a **1600-pixel** longest edge; full-screen uses
  **3072 pixels**. ImageIO chooses a decoder from a file's contents, not its name, so only
  JPEG, PNG, HEIC/HEIF, GIF, TIFF, WebP, BMP and ICO data is decoded; other formats ImageIO
  knows, such as camera RAW, are refused. Sources over **64 million pixels** or 32,768 pixels
  on a side are refused too, with a message saying so. OCR for search applies the same format
  rule, with its own 40-million-pixel limit.
  Animated formats display their first frame. SVG/PDF are not image previews.
- Retry invalidates the cached resource before re-fetching. Document Refresh clears image
  caches and rebuilds image rows after the document reload, even if Markdown is unchanged.

The downsampling follows Apple's [Image and Graphics Best Practices](https://devstreaming-cdn.apple.com/videos/wwdc/2018/219mybpx95zm9x/219/219_image_and_graphics_best_practices.pdf):
create a non-caching source, then `CGImageSourceCreateThumbnailAtIndex` with a bounded
pixel size, orientation transform and immediate thumbnail decode.

## Interaction

Failure is local to the image: filename, reason, **Tap to retry**, and **Open file**.
Each tap of **Tap to retry** discards the cached copy once and fetches the image again;
scrolling it out of view and back, or leaving and returning to the app, then uses that copy.
Open file presents the focused image viewer and retries the same safely resolved
resource; it cannot bypass path restrictions. On an explicit **Open file** action,
the resolver first checks the exact referenced path through SFTP metadata, including
an absolute path outside the document folder. A missing target shows **File not found**
with the expected path, so moved/deleted files are distinguished from existing files
blocked by the folder boundary. That metadata lookup rejects web/file/data URLs,
does not enumerate siblings or download outside-folder bytes, and is cancellable.
An explicit opening rechecks existence even when image bytes are cached; automatic
inline loading does not probe outside-folder paths. Retry repeats the same check.
Images open full-screen on tap, with
native scroll/pinch zoom and Share. A failed full-screen reload discards the previous image, shows the error and retry action, and disables Share until an image loads successfully. **Share exports the displayed downsampled image**,
not the potentially enormous original source. The system share sheet is shown only
on an explicit tap; nothing is sent automatically.

The full-screen image is an accessible image labelled with the Markdown alt text,
or its filename when alt text is blank. Dismissing the viewer restores VoiceOver
focus to the image control (or **Open file**) that presented it. Standalone image
previews use the filename and return focus to their full-screen opener.

## Verification

Generate disposable large/missing/duplicate/nested fixtures with
`python3 scripts/generate-image-fixture.py`. They are ignored under `.test-server`;
no 70 MB binary is committed. `python3 Fixtures/generate-format-fixtures.py .test-server/remote-images`
adds the small PNG, PDF, CSV and JSON that the opt-in `testStandaloneImagePDFAndText` opens. Run `scripts/test-openssh.sh swift test` for the core
checks. The real OpenSSH existence regression is
`SFTPIntegrationTests.testOpenFileDistinguishesMissingReferencesFromExistingOutsideFiles`.
Physical tests remain opt-in using `TEST_RUNNER_REMOTEFILES_REAL_SERVER=1`;
`testAuditRemoteInlineImages` uses the saved audit recent, and
`testRelativeLargeAndMissingImages` uses the dedicated fixture connection.

In September 2026 a physical iPhone loaded a real report's inline images over SFTP, a 73.5 MB PNG
(decoded to 1600 × 800, 5.1 MB) and the missing-file actions, and opened, zoomed and shared from the
full-screen viewer.

Text rows mount in a `VStack`, not a `LazyVStack`, which could keep Textual's initial empty row at
zero height and leave a document without images blank. Image downloads are still gated by viewport
geometry. A document of more than about 1,000 blocks is laid out in pieces by a layout of the
reader's own, still not a lazy stack; see
[long documents](READER_PERFORMANCE.md#long-documents-views-for-the-parts-near-the-screen-5-december-2026).
Its images keep their views throughout.

Use the reader’s **Save Original to Files** action to export original image/PDF bytes and filename instead of display pixels. See [original export](ORIGINAL_EXPORT.md).

## Standalone images and the full-screen viewer

A standalone image is shown as large as fits, centred, and never enlarged past one point per
pixel. Tapping it grows it into the full-screen viewer with the system zoom transition, showing
the reader's 1600-pixel copy at once until the 3072-pixel decode replaces it. **Share** waits for
that decode, and a failed reload discards both copies, so neither stays on screen or shareable.

The viewer, connected and offline, behaves as Photos does. Pinch zooms up to six times, and
double-tap zooms in to fill the screen or back out. Panning stops at the picture's edges. Tapping
hides the bars and turns the background black, and tapping again brings them back. Dragging down
closes the viewer unless the picture is zoomed, when the drag moves the picture instead. VoiceOver
and Switch Control keep the bars, and Escape closes the viewer with the bars hidden or shown.
