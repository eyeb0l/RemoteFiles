<a id="reader-and-preview-behavior"></a>
# Reading and previewing files

[Documentation](README.md) · [RemoteFiles](../README.md)

Select a file in a folder to open its preview. The reader does not edit the server file. Use **Refresh** to fetch the current version; **Updating…** appears if it takes more than a moment. If refresh fails, the previously loaded content stays visible and is labelled as such, with Retry and Dismiss. Coming back to a reader checks its file quietly.

Choose **Document actions → Show in Folder** to reveal a remote file in its containing folder, including files opened from Recents, Quick Open, links and search results.

With VoiceOver, opening a file moves focus to the reader's title heading, on both the phone's navigation stack and the iPad workspace. The title remains available while the loading placeholder becomes the document, so swiping forwards reaches the content instead of starting at the bottom toolbar. Bounded source previews also keep their first-line correction when syntax colouring replaces their accessibility elements.

<a id="reader-scope"></a>
## What can I open?

| File | Preview and limits |
| --- | --- |
| Markdown | UTF-8 text up to 2 MiB, as a rendered document or original source, including Mermaid, math and static embedded HTML. Tables and code blocks scroll within the document. |
| Text, configuration and source code | UTF-8 text up to 2 MiB. Empty, binary and unsupported files get an explanation. |
| HTML / HTM | UTF-8 text up to 2 MiB, as a static rendered preview or source; scripts and linked resources do not load. See [HTML previews](HTML_PREVIEWS.md). |
| SVG | A restricted static rendering or source. See [SVG previews](#svg-previews). |
| Images | JPEG, PNG, HEIC/HEIF, GIF, TIFF, WebP and BMP. Tap to open a full-screen viewer with pinch and double-tap zoom, or to share; animated images show their first frame. |
| PDF | Native scrolling and zooming, with an interactive current-page indicator (tap to jump to a page), in-document Find, Outline navigation when present, and in-memory password unlock for encrypted PDFs. A tapped link opens only an HTTP or HTTPS address (plain `http` asks for confirmation); links to other apps or schemes do nothing. |
| Audio and video | Playback and seeking after download. Compatibility depends on the device and codec; see [audio and video](AUDIO_VIDEO.md) for the full format list. |
| Certificates | A summary of `.pem`, `.crt`, `.cer`, `.der`, `.p7b`, `.p7c` and `.csr` files up to 2 MiB, with no source view. `.p12` and `.pfx` files are not opened. See [certificate previews](CERTIFICATE_PREVIEWS.md). |
| A private key in any text file | Hidden by its content. A file that is only a key shows no text, and a key in a longer document becomes `•` with a notice. See [private keys in text files](PRIVATE_KEYS_IN_TEXT.md). |

> **Download limit:** Image, PDF and media downloads are limited to 128 MiB per file. Even when a file has no supported preview, you can [save its original bytes](#save-the-original).

Images are downsampled for display. Playback stops when you leave the preview or the app goes into the background.

Markdown images load as needed over SFTP, relative to the document directory. They have bounded caches, retry, zoom and Share controls. Web, file and data image URLs never load; see [remote images](REMOTE_IMAGES.md). Tapping an HTTP or HTTPS document link may open it externally. Relative document links stay within the connection's canonical starting folder; unsafe URL schemes are blocked. See [document links](DOCUMENT_LINKS.md) for the boundary and offline behavior.

## Diagrams, equations and embedded HTML

Markdown containing Mermaid fences, mathematical notation or HTML uses an offline rich preview. Try **Explore Demo → Projects → Rich Markdown.md**. Ordinary Markdown continues to use the native renderer. See [rich Markdown rendering](MARKDOWN_RENDERING.md) for syntax and security details.

Use fenced code with the language `mermaid` for diagrams. Use `$…$` or `\(…\)` for inline math, and `$$…$$` or `\[…\]` for displayed equations. Supported static HTML includes tables, details/summary and inline formatting. Scripts, forms, embedded pages, event handlers, styles and automatic web resources are removed or blocked. Original Source and exports keep every byte unchanged.

Rich previews allow up to 32 diagrams (32 KiB and 250 edges each) and 128 equations (16 KiB each). Mermaid configuration directives and trusted TeX commands are disabled. Unsupported or oversized notation remains readable as literal text. Math uses native MathML; no remote fonts or renderer scripts are fetched. Rich-preview scroll restoration uses coordinates, and code fences remain plain code. Use Source to search literal notation that has become a diagram or equation.

<a id="document-navigation-and-original-export"></a>
## Find your place

- **Find:** Choose **Find** in the reader's bottom bar to search rendered Markdown, plain text or unlocked PDFs and move between matches. In Source mode it searches the literal source; HTML and SVG offer **Find in Source** (switching back to Rendered closes Find). Search is local, case- and diacritic-insensitive, and limited to 1,000 results in text and 500 in PDFs.

- **Headings and links:** **Headings** in the bottom bar lists parsed Markdown headings. You can also follow same-document and relative-file heading links. Repeated headings have suffixes such as `details-1`. Native Back returns to the previous reader. Missing headings and unsupported query links show an explanation and leave the current document open.

- **Reading position:** Text readers remember separate Rendered and Source positions across launches. History contains text locations, block positions, fallback coordinates and a content fingerprint, not document contents, for up to 200 connection/path pairs. Markdown prose, Source and static HTML restore the same text location after width or text-size changes; Markdown images/overflow blocks and HTML visual blocks restore a proportional position within the block. A changed document starts at the top. Older coordinate-only history and positions without an available text/block anchor retain approximate coordinate restoration. Static HTML and rich Markdown use bounded DOM inspection in an isolated app content world; document scripts and automatic resources stay blocked. Unavailable/hidden locations and HTML beyond the inspection limit retain coordinate fallback. PDFs save the page and the vertical position within it, keyed to a hash of the downloaded bytes, so a changed PDF starts at the top; zoom is not saved. A PDF opened from a search result starts at the matching page. Offline text and PDF copies share this history; see [offline files](OFFLINE_FILES.md#offline-reader). Standalone image and media previews do not persist reading history across launches, though an open audio or video preview restores its paused playback timestamp when returning from the background; rendered SVG fits its viewport. Positions save after scrolling pauses and when leaving or backgrounding. Demo does not write reading history.

Reading anchors use the same caret position when saving and restoring a text
offset. This keeps Back navigation from shifting the page when the visible anchor
falls at a paragraph boundary.

Deferred Markdown blocks keep the visible location when their measured heights
arrive after a busy main-thread layout. The bounded correction applies the final
measured change before stopping; an active scroll takes priority.

<a id="long-documents"></a>
## Large logs

For a larger **.log**, **.ndjson** or **.jsonl** file, **Last 200 Lines** reads a complete snapshot of up to 8 MiB. The viewer screens the whole file for private keys before selecting the last lines, and shows only the bytes it screened, so a log can be written to while it is open. It refuses a log with part of a key in it: a line that names a private key beside dashes, as a key's first and last lines do. A line that only mentions a private key is fine. A leading block of encoded lines can be part of a private key carried over during log rotation. The viewer withholds these logs, including indented continuations. This can also prevent a log that starts with ordinary encoded data from opening. **Load Earlier Lines** reveals 200 more lines from that snapshot. **Refresh** checks a new snapshot and **Follow** requests one every ten seconds while active. This can use up to 8 MiB per refresh. The viewer is read-only and the editor retains its 2 MiB limit.

## Long documents

A rendered Markdown document of more than about 1,000 blocks (paragraphs, headings and list items, with four table cells counted as one) or more than 250,000 characters of prose is laid out a few screens at a time. A shorter document is laid out at once, as before. Only the part near the screen has views; the rest is empty space of the height it had when last shown, or of an estimate until it has been shown. A document of 2 MiB opens in about the time a short one does, and reading it through holds no more than the twenty screens around where you are. Find, Headings, links and the saved reading position work as in any document, and a result or heading far from the screen is laid out when you go to it.

What differs from a shorter document:

- **Selection** stays within one part of the document, a section or about eight blocks, as it already stops at an image. The part holding a selection keeps it while you scroll away and back, and selecting in another part or tapping the text ends it, so the document has one selection at a time. Use **Source** to select across the whole text.
- **A hard flick** that carries further than the text already laid out, about eight screens, passes over grey lines where the text will be while it is moving too fast to read, and stops among text that is there. Laying text out stops the screen for a few frames, so it is done where a flick will stop and while the document is still, not under text that is moving. The lines have the number and the lengths the text is expected to have, not its words; a scroll caught by a finger on the way shows them until its text is laid out, once the finger has stayed for a moment (80 ms) or slowed: a finger that is off again at once, flicking on, is given none. Flicking again and again as fast as possible, there is little but the lines until the last flick is left to stop.
- **The scroll indicator** is approximate until the parts it passes have been shown, since their heights are estimates until then. What is on screen doesn't move when a part above takes its real height.
- **Reading position** is kept as a part of the document and how far through it. Opening the document again at the same width and text size shows exactly the same place. After rotating, resizing or changing the text size the place is the same proportion of the way through that part, which measured within a line of where it was in plain text and can be a few lines out where a part mixes text with code or a table. A place left part-way down a picture that takes more than a second or so to arrive comes back with the text under the picture where it was and the picture's foot above it, not the same way down the picture: text already on screen is not moved for a picture that comes late. A position saved by an earlier version, or before a document came to be laid out in parts, is restored to the part that holds it: in text, near where it was, below any listing or table earlier in that part; on a picture, the same proportion of the way down it. One saved in a table or a code block starts at the top once.
- **A numbered list** divided between two parts sizes the space for its numbers in each part, so where the numbers gain a digit the items of one part can sit a digit's width further in than their neighbours.
- **A quotation** of more than about twenty-five paragraphs has a small break in the rule down its side where two parts meet.
- **A wide table or code block** scrolled sideways returns to its start once its part of the document has been more than ten screens away.
- **VoiceOver** has the parts with views to read, so its rotor lists the headings and links near where you are; **Headings** lists every one. Reading a long document through with VoiceOver has not yet been tried on a device.
- **A single table of more than 4,000 cells, or a single list item holding more than 1,000 blocks,** isn't rendered, because it can be neither laid out at once nor divided: the reader shows **Rendered Preview Unavailable**, and **Source** shows the text. See [structure limits](MARKDOWN_RENDERING.md#structure-limits).

Documents with Mermaid, math or embedded HTML use the rich renderer, which lays its page out itself, is not divided and is not held to that last limit. The design and its measurements are in [long documents](READER_PERFORMANCE.md#long-documents-views-for-the-parts-near-the-screen-5-december-2026).

## Read source

The bottom bar switches Markdown, HTML and SVG between **Rendered** and **Source**.
If WebKit stops, the reader reloads the preview automatically (stopping immediately on a back-to-back failure during reload, and capping automatic recoveries at three per opened document). **Try Again** is available
on the error screen, including when reading an offline copy.

<img src="screenshots/reader-source-anchors-iphone.png" width="240" alt="Native selectable Swift source with syntax colors and wrapped lines on an iPhone simulator">

*Bundled demo source on the iPhone 18 Pro simulator, iOS 27.2.*

Use **Source** where offered to see the original text. Supported languages are highlighted locally using the filename, including Swift, JavaScript/TypeScript, Python, JSON, YAML, shell, HTML/CSS and SQL. **Copy Source** and the certificate **Copy** actions stay on this device (they are not sent to your other devices by Universal Clipboard) and leave the clipboard after ten minutes, because source can hold passwords and tokens that private-key hiding does not recognise. Selection and **Copy Source** retain the original text. For unfamiliar formats or large or complex sources, the reader displays plain text instead: highlighting is limited to 256 KiB and 16,000 tokens. The same limits apply to rendered Markdown code fences; they fall back to plain code without losing content. The text-preview limit remains 2 MiB.

Lines wrap by default. Choose **Document actions → Wrap Lines** to turn wrapping off and scroll horizontally; the preference is remembered. Very long lines and large documents use a width-bounded read-only view to avoid an oversized layout surface. The actions menu explains when this limit applies. Malformed JSON remains readable as source.

Source uses a selectable native text viewport for both short and long documents. Highlighting is prepared off the main actor; plain text appears first. A file over 256 KiB, or with any line over 4,096 bytes (a minified script, an embedded image), stays plain: colouring a long line takes time that grows with the square of its length. The local token cache holds at most two documents within an estimated 2 MiB, and clears on disconnect, backgrounding or memory warning. No remote scripts are loaded for highlighting.

### Full screen

To see only a text file's text, press ⌃⌘F or tap **Full Screen**. Where the reader bar is wide, as on an iPad, Full Screen is the arrows at its leading end. In a narrow layout, such as an iPhone or a narrow iPad window, that end holds Back and the title needs the room, so Full Screen is in **Document actions**. The navigation and bottom bars, the status bar and the home indicator go, and on an iPad the library and folder columns close, so the reader has the whole window. Two small buttons stay at the top: **Edit**, where the file can be edited, and **Exit Full Screen**. On an iPhone they sit beside the camera housing, in the band the status bar used; in landscape and on an iPad they have a row of their own above the text. Neither covers the text. An iPad window keeps its status bar.

Full screen ends with **Exit Full Screen**, ⌃⌘F or Escape (Escape closes an open Find first). The reader's keyboard shortcuts still work: ⌘F opens Find above the text, below the two buttons. Opening another file, or a file that turns out not to be text, brings the bars back; on an iPad the columns that were showing come back too. Resizing an iPad window keeps full screen, even when the window changes between columns and a single stack.

Editing from full screen opens the [editor](FILE_MANAGEMENT.md#full-screen-editing) full screen as well. The reader and its editor share the setting, so leaving full screen in one leaves it in both.

| iPhone reader | iPhone editor | iPad reader |
| --- | --- | --- |
| <img src="screenshots/full-screen/iphone-reader.png" width="200" alt="Swift source filling an iPhone screen, with Edit and Exit Full Screen beside the camera housing"> | <img src="screenshots/full-screen/iphone-editor.png" width="200" alt="The editor full screen above the keyboard, with Save and Exit Full Screen beside the camera housing"> | <img src="screenshots/full-screen/ipad-reader.png" width="380" alt="Swift source across a landscape iPad window with no library or folder column, Edit and Exit Full Screen at the top right"> |

*Bundled demo source on iPhone 18 Pro and iPad Pro 11-inch (M5) simulators, iOS 27.2.*

### Edit

The pencil in a text file's toolbar opens it in the [editor](FILE_MANAGEMENT.md#editing-text-files), which saves back to the server and returns here showing what was saved. It is offered for whole text files on a live connection, not for offline copies.

### Hidden characters that reorder text

Unicode has characters that show nothing and change the order the text after them is displayed in. Placed in source code, they can make a line read as one thing while a compiler is given another. When a document contains any of them (the embeddings, overrides and isolates, U+202A, U+202B, U+202D, U+202E and U+2066 to U+2068), a notice above it says how many, in **Rendered** and in **Source**. The text itself is shown unchanged, and **Copy Source** copies it unchanged. The left-to-right and right-to-left marks that ordinary Arabic and Hebrew text uses are not counted. File names are handled separately: a direction character in a name is shown as a replacement character, so the name appears in stored order.

<img src="screenshots/reader-direction-notice-iphone.png" width="320" alt="An orange notice reading 3 Hidden Characters Reorder Text above four lines of Swift source">

*The notice above a source file whose second line is stored as `if isAdmin { /* ` + override + ` } ` + isolate + `begin admins only */ grant()`, so the closing brace is inside the comment's displayed text. Rendered in the test host on the iPhone 18 Pro simulator, iOS 27.2, without the reader's bars.*

## Save the original

Choose **Save Original to Files** in the reader toolbar to save a copy through the native Files picker. Preparation streams the original file, up to 128 MiB, preserving its exact bytes and selected filename and extension. You can cancel preparation. Temporary exports expire after ten minutes and are removed on dismissal, navigation away, disconnect or backgrounding. See [original export](ORIGINAL_EXPORT.md) for confinement and lifecycle details.

For a persistent queue of arbitrary originals, use **Download** in a file’s folder context menu and manage it in **Downloads**. See [managed downloads](DOWNLOADS.md).

<a id="offline-copies"></a>
For an on-device copy available without SFTP, choose **Document actions → Keep Offline**. To save a folder tree, choose **Folder actions → Keep Folder Offline**. Offline copies update only when requested. See [offline files and folders](OFFLINE_FILES.md) for limits, local links and preview differences.

<a id="json-and-svg-previews"></a>
## SVG previews

Rendered SVG supports a static subset (paths, shapes, groups, gradients, local references and text), up to 512 KiB, 10,000 elements and 64 levels. An unsupported, malformed or overly complex SVG shows an explanation while keeping source available.

Scripts, event handlers, animation, embedded images, HTML and external resources are rejected. Only reserialized, allowlisted SVG enters a nonpersistent WebKit view with JavaScript disabled, a restrictive content security policy, resource blocking and external navigation denied. The rendering copy is separate from Source and Save Original. Rendered SVG previews include a light/dark canvas toggle (remembered across SVGs) so dark-stroke artwork stays legible in Dark Mode.

When the app becomes inactive or backgrounded, an opaque window-level privacy cover sits above readers and presented sheets for the app switcher snapshot. Returning removes the cover without changing navigation or reader position.

Control Centre, Notification Centre, a system prompt and Face ID make the app inactive without closing its connection. Becoming active again then reads nothing again: the folder isn't listed again, a search carries on, the Saved Search Index sheet stays open on its build, and a video waits paused where it was. Only a return from the background starts a new session and checks what's on screen with the server. The one exception is a connection that had failed, which is tried again, because what made the app inactive may be what it was waiting for: the Local Network prompt, or Wi-Fi turned on in Control Centre.

## Reader memory

Leaving a connected reader releases its decoded preview and parsed navigation index. Backgrounding unmounts the renderer and releases its parsed index, while retaining the selected reader’s bounded original text so a failed reconnect can still show the previous copy. Returning prepares them again from the bounded raw-byte cache when available and revalidates with the server. Offline readers release their local preview and verified lease when inactive. Reading anchors remain small and contain no document text.

A long rendered document holds views for the parts within eight screens of what is visible once it is at rest, keeps those within ten screens, and lets the rest go as you scroll; see [long documents](#long-documents). That is the reach of a hard flick either way. It measured 55 MiB with a long document open at its top and 34 MiB more at most on the way to its end, on the simulator. A part with a selection, or one holding a Find result or heading on its way to being shown, keeps its views wherever the screen is.

Markdown overflow geometry retains at most 64 entries within an estimated 2 MiB budget. It clears on reader detachment, inactivity and memory warnings. Oversized entries are not cached; their content still renders. This is an accounting budget for cached geometry keys, not a bound on the renderer's total resident memory. The active document still needs its parsed text and native layout. Physical-device memory and layout acceptance remain separate from simulator checks.
