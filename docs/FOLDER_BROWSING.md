# Folder browsing

[Documentation](README.md) · [RemoteFiles](../README.md)

Open **Quick Open** from the library or press **⌘P**. Space-separated fragments match a name or its parent folders in recent files, favourites, remembered listings and offline copies. These suggestions use local data. Enable **Show Hidden Files** to include hidden paths. Use ↑ and ↓ to select a result, Return to open it and Escape to cancel. For an absolute path, Quick Open selects the active server, or the only saved server if there is just one. Check or choose the server, then press Return or **Open Path** to connect.

Swipe left or touch and hold a favourite in the library to remove it, even if the server is unavailable. Saved connections also offer **Edit Connection** and **Delete Connection** on a left swipe.

Folders list their contents with folders first. Use **Folder actions** to refresh, show hidden files, add a favourite, or choose how the folder is sorted. The title menu lists the folder's ancestors and copies its path. The search field filters this folder, searches names in its subfolders, or searches file contents. **Search Options** adds matching filters, PDF text and on-device OCR; **Saved Search Index** builds a local text snapshot for repeated searches.

A name is shown with its letters in the order they are stored. Characters that silently reverse or reorder text, with which `invoice…fdp.html` can be made to read as `invoicelmth.pdf`, appear as a replacement mark (`�`), so the real ending is at the end. A file with such a character in its name opens and previews as usual, but can't be downloaded, kept offline or saved to Files, because the copy would carry the misleading name; a folder kept offline leaves it out and counts it.

A folder can contain up to 250,000 entries and 128 MiB of decoded name and attribute metadata, and its names and paths may take 128 MiB once listed. One name may be at most 4,096 bytes. If a folder exceeds a limit, the app shows an error rather than a silently incomplete listing. Listings nobody is waiting to see (a search or index walk, a folder listed ahead, a quiet check) have a 16 MiB limit instead, about 100,000 ordinary names, because many run at once. Individual SFTP frames are capped at 1 MiB before their declared body is buffered.

| Linked folder | File and broken links | Sorted by size |
| --- | --- | --- |
| <img src="screenshots/folder-browsing/linked-folder.jpg" width="240" alt="Current reports, a link to a folder, listed with the other folders"> | <img src="screenshots/folder-browsing/file-and-broken-links.jpg" width="240" alt="Latest report described as a link to a file, and Old notes as a broken link"> | <img src="screenshots/folder-browsing/sorted-by-size.jpg" width="240" alt="Files sorted from largest to smallest after the folders"> |

*Screenshots from the demo workspace.*

## Opening folders quickly

A folder with nothing to show yet shows its first rows about 100 ms after they arrive, if the rest hasn't come by then, and shows more each time what has arrived grows by half. Until the listing is complete **Updating…** stays on screen, the rows may move as more arrive, and links not yet resolved say **Symbolic link**. A folder already on screen keeps its complete rows until the new listing is complete, so nothing moves. Partial rows are never remembered. If a listing fails partway, the rows that arrived stay on screen with the error, and the folder is listed again when next shown.

While a folder is on screen, RemoteFiles lists up to six of its subfolders it doesn't already remember, one at a time, so opening one shows its rows straight away. This work shares a second SFTP channel with folder search, over the session already open: it never connects, unlocks a key or replaces another server's session, and a slow or unreadable folder can't delay what you tapped. Links and hidden folders are not listed ahead. It stops at the first failure, when you open another server, and in Low Power Mode or on a network with Low Data Mode on.

Up to 48 folders (40,000 names and 16 MiB of names and paths in total) are remembered in memory; the newest always stays. A remembered folder appears immediately and is checked quietly if it was listed more than 20 seconds ago, including when you return to it: rows change only if the listing did, and a failed check changes nothing until you choose **Refresh**. An explicit **Refresh** or a reconnect shows **Updating…** if it takes more than a moment.

Going to the background keeps remembered names in memory while the connection closes, so returning shows them at once while the app reconnects, and each is checked again when next shown. Names read with a passphrase-protected key are forgotten, since that key locks again. **Disconnect**, editing or deleting a connection, a memory warning, and a connection failing a host-key or key check forget them.

## Symbolic links

While listing a folder, RemoteFiles looks up where its symbolic links point. It resolves links in parallel, sending `REALPATH` and `STAT` together for each, so a folder of links costs about one more round trip.

- **Link to a folder:** shown with a folder icon and **Link to folder**, sorted with the folders, and opened in one tap.
- **Link to a file:** shown like its target, for example **Link to file · 1 KB · 22 Sep 2026**, and opened in one tap. Saving the original keeps the link's own name.
- **Broken link:** the target is missing or the link is part of a loop. Tapping it checks the server again, so a repaired link still opens.
- **Unresolved link:** shown as **Symbolic link** and resolved when tapped. This covers permission errors, transport failures, and links after the first 256 in one folder.

Links open their canonical target, so the folder's title menu shows where you actually are. Like the listing itself, a resolved target can become stale; **Refresh** lists the folder and its links again. Browsing is not confined to the starting folder, and neither are files and folders you choose to download, keep offline or save: each stays within its own canonical folder. Relative document links and Markdown images, which a document chooses rather than you, keep the starting-folder check.

## Sorting

Choose **Folder actions → Sort By**:

- **Name** (default): natural order, so `Report 2` comes before `Report 10`.
- **Date Modified:** newest first.
- **Size:** largest first.
- **Kind:** grouped by file extension.

Folders, including links to folders, always come first. Size and date describe what a link opens. Entries without a size or date sort last, and ties fall back to the name. Filtering and hidden files apply before sorting.

The choice is remembered per connection and folder. Windows sharing a library see each other's choices immediately on lookup. The app saves them in the background to a protected file excluded from backups. A choice made while the initial listing is loading is saved once an accepted partial or complete listing supplies the canonical folder path. Choosing **Name** removes the folder's saved choice, at most 200 choices are kept (the least recently changed is dropped first), and deleting a connection forgets its folders. Demo mode never saves sort choices.

## Searching subfolders

Type in the search field below the navigation title, then choose a scope:

- **This Folder:** filters the names already listed, instantly.
- **Subfolders:** searches names in this folder and every folder below it.
- **Contents:** searches source text in this folder and its subfolders, optionally including PDF text and OCR. Results show the first matching line or PDF page and a short snippet.

When the folder has a saved index, **Contents** starts with **Saved**. Choose **Live** to search the server instead. An unreadable index does not switch the query to the server. Saved shows the snapshot date and document count. It searches local text, even when the remote file has since changed. Opening a result reads the current file and checks the saved folder boundary. Use **Show in Folder** before editing a saved result. Text results start Find with the search options intact. If a match occurs only in Markdown syntax, the reader shows Source. The reader checks the source line and the position of the match, so an inserted line above it need not break the jump. When extraction stopped mid-line, the check covers only the available prefix. If the original passage is missing or ambiguous, Find says **Passage changed**.

Removing or replacing a saved index updates other open windows for the same server and folder. If the saved text disappears, **Saved** stays selected. Choose **Live** to run the query on the server.

Matching is literal and ignores case by default. Use **Custom Extensions** for a comma-separated list such as **md, txt, swift**. In **Folder actions → Search Options**, enable **Match Case** or **Whole Words**, or choose a **File Type** extension filter. Whole-word matching treats Unicode letters, numbers, combining marks and underscores as word characters: `report` does not match `report_2026`. These controls apply to all three scopes; a file-type filter excludes folder and link rows from matches while subfolder traversal continues. The picker offers `.md`, `.txt`, `.pdf`, `.png` and `.jpg`; each choice matches that extension, ignoring its case. There is no regular-expression syntax.

Search stays in the navigation bar so result rows remain tappable after the keyboard closes.

<img src="screenshots/folder-browsing/subfolder-search-navigation-bar.png" width="240" alt="Navigation-bar search in Projects for review: matches in this folder, in Reports, and in Reports/2026, after searching five folders">

*Screenshot from the demo workspace.*

Subfolder and contents searches, including **Match Case**, **Whole Words** and file extension filters, automatically use a read-only helper on Linux servers with SSH command access, Python 3.7 or newer, and accessible procfs directory identities (Linux 5.14 or newer). SFTP-only accounts, macOS/BSD servers, restricted or unavailable procfs, missing interpreters, and incompatible helpers automatically use the existing SFTP search. PDF/OCR searches and index builds use bounded SFTP traversal and local matching. No setup, server installation or account write access is required. Live searches do not require a saved index. Each result says where it was found, such as **In Reports/2026**, and opens like any other row. Results stay while you open one and come back.

A fixed, single-line Python command reads the helper script and the request as separate base64 lines from standard input. Other accounts on a shared server cannot read the query or folder in the process list. The login shell never has to parse the script’s quotes, backslashes or line breaks.

- **SFTP fallback:** after typing pauses, the search lists eight folders at a time, up to 64 while the server keeps answering within two seconds and fewer again if it takes more than five. It shows results nearest folder first, so nearer matches always count first towards the limit. Normally it makes its own requests on its own SFTP channel, isolating browsing from its queue and cancellation. Servers with few session slots can instead share the browsing channel; see [channel limits](SERVER_COMPATIBILITY.md#session-channel-limits). The screen refreshes at most ten times a second. Changing the text or scope, refreshing, disconnecting or leaving the app stops it; coming back from a result shows the finished search again without repeating it.
- **Contents over SFTP:** file reads and directory listings overlap. Results appear in walk order. Reads count against the search budget as soon as they start.
- **What it skips:** links are matched by name but never followed, so the search stays inside the folder and can't loop. Hidden files and folders are skipped unless **Show Hidden Files** is on. A folder that can't be read, has gone, or times out is counted and skipped. In the SFTP fallback, a timeout closes the search's SFTP channel, so a folder whose listing fails with it is listed once more; if the connection has really ended, the search stops with an error.
- **Limits:** a folder with more than 16 MiB of names is counted as one that could not be listed, and the search goes on. While listings that have arrived hold more than 32 MiB of names, no further folder is listed until some are reported. A search lists at most 1,000 folders, goes at most 16 levels down, shows at most 500 matches, and starts no new listings after 30 seconds, including recovery retries. If an interrupted listing needs a retry after that deadline, the search stops with the time limit and keeps results already reported; it does not count the interrupted folder as unreadable. The line above the results says how many folders were searched, how many couldn't be read, and which limit stopped it. To go further, open a subfolder and search from there.

<a id="server-assisted-search"></a>
### How server-assisted search works

The Linux helper is optional and runs over the existing authenticated SSH connection. When its safety checks or prerequisites are unavailable, the app falls back to SFTP. It needs two session channels beside browsing's; on a server allowing fewer, search uses SFTP, and a refusal caused only by channels that are still closing or by the walk's channel is retried rather than remembered (see [channel limits](SERVER_COMPATIBILITY.md#session-channel-limits)). Real Linux transport validation and its reproducible fixture are documented in [Linux search acceptance](../Tests/LinuxSearchAcceptance/README.md).

A dedicated SFTP channel holds the selected directory open while the helper verifies its kernel identity and walks that folder breadth first, and filters out definite non-matches before transferring candidates. Setting this up takes about four round trips on that channel: requests that don't depend on an earlier answer go together, and their answers are still judged in the order that makes them safe. It uses the existing authenticated SSH connection and host-key trust, including jump hosts. A separate exec channel owns the search; cancellation, a deadline or excess output closes that channel while browsing remains connected. Unsupported command access is remembered until the connection is recreated. Trust failures, connection loss and timeouts remain errors.

Names search transfers candidate metadata only. Contents search reads supported files on the server and transfers candidate file bytes so the app can apply its existing Foundation matching, binary validation, line numbers and snippets. The app checks every result against the selected extensions, case and Unicode word boundaries. The helper narrows eligible extensions before reading files and skips names that cannot be represented as UTF-8, counting them as skipped entries (including folders with non-UTF-8 names, which are not descended into). Unicode candidates are retained conservatively to avoid changing matching semantics; their data savings may be smaller. The query and folder are sent as encoded data on the helper's standard input, never as arguments and never evaluated as shell syntax. The helper runs in memory with isolated Python imports and bytecode writing disabled.

Server results arrive as the helper finds them, a folder at a time and at most ten times a second. Each folder's matches use the app's natural name ordering, with nearer folders first. Folders come in the order the server walked them, which sets accents and case aside as the app does, but can still differ from the app's order for some scripts and punctuation. Once more matches arrive than the search keeps, the app stops listening and the helper ends. The scan retains at most 500 final matches, but can inspect more candidates before the app applies that limit; folder/file/byte/time budgets still bound the work. At a file or time limit the subset can differ from the SFTP fallback because server directory ordering is independent of the device locale. The adapter identifies the single new directory descriptor by looking up descriptors 0 to 31 through SFTP procfs either side of opening the folder; one that is open in neither lookup, or more than one new one, means falling back. It requires a live READLINK, then a REALPATH to the same folder, and reads its inode, mount ID and mount namespace. The helper opens the canonical path with no-follow operations and requires all three identities to match before listing or reading user data. SFTP retains the original handle until the helper finishes, preventing inode reuse. Traversal stays relative to the verified directory descriptor and never follows a listed link. This works with normal OpenSSH process-inspection protections: neither process reads another process's procfs descriptors. Identical path strings alone cannot enable the helper; unavailable identity metadata causes SFTP fallback. It checks regular-file status after opening and uses nonblocking opens to reject files replaced by special devices or FIFOs.

The helper has the same default depth, folder, file, byte and time budgets as SFTP search. It also caps directory metadata at 100,000 entries, candidate output at 10,000 entries and the SSH response at 24 MiB including stderr. Every line of the helper's output is checked as it arrives, and the limits apply across all of them. Exceeding the 24 MiB response limit ends that search with the results already found. If the helper hits its candidate or entry cap, or proves incompatible part way through, the SFTP fallback keeps the results already shown, counts them towards its match limit, avoids repeating them and carries on with its normal search budget. Server file-read counts describe work done remotely, not bytes transferred over the network. Each SFTP fallback folder still takes at least one network round trip.

## Searching file contents

Choose **Contents** after typing a phrase. By default, this searches supported text files on the server when available and otherwise reads them over SFTP. It searches Markdown, source code, configuration files, HTML and SVG source, and the reader's other text candidates, including extensionless files. Only valid UTF-8 without binary control bytes is searched. [Certificate files](CERTIFICATE_PREVIEWS.md#search-and-private-keys) are never read for contents, even when hidden, because they can hold a private key. HTML and SVG remain source searches; scripts and linked resources are never loaded or executed.

[A private key in a text file](PRIVATE_KEYS_IN_TEXT.md) is hidden before matching, so its text is never a result or saved in an index.

To search documents and scans, choose **Folder actions → Search Options**:

- **Include PDF Text:** extracts embedded text from PDFs on the device. Results identify the matching page.
- **Recognize Text in Images and Scans:** uses on-device OCR for supported images. It also recognizes PDF pages: with **Include PDF Text** enabled, only pages without embedded text undergo OCR; with PDF text disabled, pages are rasterized for OCR. When both options are enabled, OCR does not supplement partially searchable pages.

Try **Explore Demo → Projects → Search samples** and search contents for `INVOICE`. The bundled synthetic examples include a PDF with embedded text on page 2, a scanned PDF, and an image. The [fixture generator](../Fixtures/generate-search-fixtures.swift) reproduces these samples.

| Live PDF/OCR search | Saved PDF/OCR search |
| --- | --- |
| <img src="screenshots/folder-browsing/pdf-ocr-search-physical-iphone.png" width="240" alt="Live search finds text in an image, a scanned PDF page and embedded PDF text on page 2"> | <img src="screenshots/folder-browsing/pdf-ocr-index-physical-iphone.png" width="240" alt="The saved index finds the same three synthetic PDF and image matches"> |

*Screenshots from a passing signed Release UI test on a physical iPhone 17 Pro running iOS 27.2, using only bundled synthetic samples.*

<img src="screenshots/folder-browsing/pdf-result-matching-page-simulator.png" width="240" alt="Text sample.pdf opened from its search result, with the page indicator showing Page 2 of 2">

*Opening the embedded-text result shows its matching page. Captured from the passing UI test on an iPhone 18 Pro Simulator running iOS 27.2. The manual UTF-8 content-search journey passed on a physical iPad ([18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)); it has not run on the iPhone.*

Both options are off for an ordinary live search. OCR uses up to three supported device-preferred languages, falling back to English when none match. On an iPhone or iPad, Vision chooses the compute devices for its accurate model. If that model fails, the fast model gets one CPU attempt within the original time budget. Cancellation prevents that fallback. The simulator and macOS prefer the CPU for both models. PDF parsing, rendering and recognition run on a dedicated queue. The fast model supports fewer languages and can be less accurate. OCR can miss or misread text, especially handwriting, small text, unusual layouts and low-quality scans. Only the first frame of a multi-frame image is searched. Archives, audio and video remain unsupported, and encrypted or invalid PDFs cannot be searched. No document bytes or recognized text are sent to an OCR service.

| iPhone | iPad folder column |
| --- | --- |
| <img src="screenshots/folder-browsing/contents-search-iphone.png" width="240" alt="Contents search finds distance disappear in three reports, showing source line 13"> | <img src="screenshots/folder-browsing/contents-search-ipad.png" width="420" alt="The same content search in the iPad folder column beside the library and preview pane"> |

*Screenshots from passing simulator tests using demo files.*

Results contain one match per file, nearest folder first and by name within each folder. SFTP fallback matches appear as each file is checked; server-assisted matches arrive in batches. The line number refers to source text or recognized image text; PDF matches show a page number. Opening a result uses the ordinary reader. A PDF result opens at its matching page instead of the saved reading position; later scrolling is saved as usual. If the current PDF no longer has that page, it opens at its saved position or the top. Other results keep their existing reading position. Use **Find in Document** in supported text readers to move between matches there. Completed results stay when you return; refresh starts a new search. The same controls and results work in the iPad folder column.

The search lists up to 1,000 folders, descends at most 16 levels, reads at most 500 candidate files, and retains at most 500 matching files. The default file-size limit is 256 KiB; enabling PDF text or OCR raises it to 2 MiB for supported files. Every search retains the conservative 16 MiB file-data read budget; directory listings and SSH protocol overhead are additional. Files advertised as larger are skipped without reading; unknown or stale sizes are still bounded by the transport. Failed reads reserve their entire possible transfer, including the EOF sentinel, so repeated failures cannot evade the budget.

Extraction examines at most 20 pages per PDF and keeps at most 256 KiB of UTF-8 text per file, with a separate 16 MiB extracted-text budget. Images exceeding 40 million pixels or 32,768 pixels on either side are rejected before raster decoding. OCR images and rendered PDF pages are reduced to at most 2,048 pixels on either side. The progress summary reports files with truncated extraction so a missing match is not evidence that the rest of a document contains no match.

Reads run one at a time; the SFTP fallback also has a bounded directory-listing window. No new listing, read or recovery retry starts after the 30-second scheduling budget; requests already sent may finish within their own transport deadline. PDF/OCR extraction checks cancellation and time between stages, pages and recognition requests. Framework parsing and rasterization are synchronous, so the scheduling budget is not a hard CPU timeout. Results already found are retained when a limit is reached.

Hidden files/folders follow **Show Hidden Files**. Listed symbolic links are never read or traversed. Each file read rechecks canonical confinement to the selected search folder, so a file replaced by an outside link cannot supply results. A folder moved outside that boundary is skipped. Unreadable, missing and timed-out files are counted; an interrupted connection is retried once within the same budgets, and persistent connection or trust failures remain errors. Names search still makes no file-content reads.

Changing the query, options or scope, refreshing, navigating away from the folder, backgrounding or disconnecting cancels the search. The iPad folder can stay visible while you read a result, so its bounded search can continue there. Live searches do not write contents or snippets to an index or search cache. The query is sent only to the selected server when using its optional helper. Cellular data usage can be substantial: search from a narrower folder for faster results.

## Saved search indexes

<img src="screenshots/folder-browsing/saved-search-index-iphone.png" width="240" alt="Saved index search finds three Markdown documents with source line snippets">

*Saved-index results from the passing iPhone simulator demo test.*

Choose **Folder actions → Saved Search Index**, then tap **Build Index**. PDF text is enabled by default in this view; OCR remains opt-in under **Options**, which also holds the case, whole-word and file-type controls. Hidden files follow the folder's **Show Hidden Files** setting. Building reads supported files using the same canonical, read-only SFTP confinement as live content search and saves only their searchable text and file metadata on this device. It does not install anything on the server or save original files for offline reading.

The saved view shows when the index was built, how many files it contains and whether coverage is partial. New builds also report the limit reached and counts of skipped, unreadable or partly indexed files and folders. Older snapshots retain a general warning until updated. **Options** opens on the PDF and OCR choices the index was built with; changing them applies to the next build or update. Search its saved contents with the same case, whole-word and file-type controls; these queries perform no remote reads. Indexes persist across app launches. To reflect remote changes, choose **Update Index** or **Rebuild Index**, or turn on [**Update Automatically**](#updating-automatically); **Delete Index** removes the saved text.

<img src="screenshots/simplified-ui/index-options.png" width="240" alt="Saved Search Index with Options expanded, showing Include PDF Text on, Recognize Text in Images and Scans off, Match Case, Whole Words and File Type">

*Saved Search Index with **Options** expanded, from a Demo simulator run.*

<a id="updating-an-index"></a>
**Update Index** lists every folder again, so it adds new files and drops removed ones, but it reads a file only when it is new or the listing shows a different size or modification date. Other files keep their saved text, and the view then says how many files it read and how many it kept. Files the listing gives no modification date for, and files whose saved text stopped at a limit, are always read again. Changing the PDF, OCR or hidden-file choices makes the next update read every file; reopening the sheet starts from the saved index's choices. **Rebuild Index** reads every file. Use it after a change that keeps a file's size and modification date, such as an edit within the same second as the last read, or a copy that preserves dates.

<img src="screenshots/folder-browsing/saved-search-index-update-iphone.png" width="240" alt="Saved Search Index after Update Index, reporting that it read 3 new or changed files and kept 2 unchanged">

*Updating the demo Reports index on an iPhone 17 simulator: two reports list a modification date and are kept.*

<a id="updating-automatically"></a>
**Update Automatically** is off for a new index. Turn it on in the index's sheet, and opening that folder runs **Update Index** in the background when the index is more than 15 minutes old; turning it on updates an older index straight away. Only the indexed folder itself starts an update, not its subfolders. An automatic update uses the index's own PDF, OCR and hidden-file choices, so it keeps unchanged files, has the same limits as a manual update, and replaces the snapshot only when it finishes. The sheet shows its progress while it runs, with **Stop Update**, and afterwards how many files it read and kept, or why it failed. A failed update tries again when the folder is opened after another 15 minutes.

Updates run only while the app is open and connected. Leaving the app, disconnecting, or editing the connection stops an update without saving it, and opening the folder again starts it over. Disconnecting one server cancels its pending checks and running updates. Updates on other connected servers continue. An index never updates while the app is in the background. **Update Index**, **Rebuild Index** and **Delete Index** replace a running automatic update, and while one of them is building, in this window or another, no automatic update of that index starts; it runs when the folder is next opened, if the index is still old enough. Updates use the current network, including cellular data, like a manual update. Deleting or evicting an index turns the setting off; it stays on through updates and rebuilds. The setting is stored next to the indexes, naming each only by its hashed key.

<img src="screenshots/folder-browsing/saved-search-index-automatic-iphone.png" width="240" alt="Saved Search Index with Update Automatically on, reporting that it updated automatically, reading 3 new or changed files and keeping 2 unchanged">

*After relaunching the demo and opening Reports, the index updated itself. Captured from the passing UI test on an iPhone 18 Pro Simulator, with the demo-only `--index-update-interval 0` so the new index counts as old enough.*

An index is a snapshot, not a current inventory. Unsupported or unreadable files, excluded pages, and exhausted limits can leave it incomplete, as can files whose path contains a control character such as a line break: an index can't save such a path, so those files are left out unread and counted rather than making the whole index impossible to save; the saved view explains the gaps. A finished update or rebuild replaces the entire previous snapshot, including removing files no longer found. Cancellation or a fatal build error leaves the previous saved index intact. Opening a result reads the current remote file under the original canonical folder boundary, so the displayed contents may differ or the file may no longer exist. Text, PDF/image previews and their resources, **Save Original**, and **Keep Offline** reject a folder redirected after indexing. Saved-result media rechecks this boundary with a new download rather than reusing an ordinary preview cache. A saved index is not a substitute for [Keep Offline](OFFLINE_FILES.md).

Default builds cover at most 1,000 folders, 16 levels and 500 candidate files, with 2 MiB per file, 16 MiB of charged file-data reads, 20 pages per PDF, 256 KiB of extracted text per file, and 16 MiB of extracted text overall. Manual builds, rebuilds and automatic updates allow three minutes for scheduling and extraction, with the same checks between stages as live search. Live search keeps its 30-second budget. Build from a subfolder when a larger tree exceeds these bounds. Kept files transfer nothing, so they do not use the 16 MiB read budget, but they still count towards the 500-file and 16 MiB text limits. An update after a build that ran out of time or read budget can therefore continue with files the previous build did not reach.

Storage is limited to eight indexes and 128 MiB per index library, with at most 500 documents, 16 MiB of text and 32 MiB of encoded data in one index. New snapshots use LZFSE compression with an integrity checksum. The 32 MiB cap applies both on disk and during decompression. Older JSON snapshots remain readable. A small protected manifest records each hashed key, connection ID, creation date and file identity so freshness checks and connection removal usually need no document reads. Each library caches at most one validated snapshot in memory. The active library releases it on a memory warning or when the app enters the background. Saving another index evicts the oldest saved indexes when necessary. Saves replace files atomically; the index directory is excluded from backups and index files use complete file protection on iOS. Each index is isolated by the full connection profile and canonical root. Editing or deleting a connection, or resetting its host or jump-host trust, removes its indexes. Demo indexes use a separate library. Names are kept as the server's bytes: a file or folder whose name contains a backslash, as files copied from Windows often do, is indexed and searched like any other. An index is never refused for one such name.
