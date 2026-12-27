# Rename, move, delete and edit

[← Documentation](README.md)

RemoteFiles can rename, move and delete files and folders on a server, and edit text files in place. Each is something you ask for by name; browsing, reading and searching still write nothing. Everything here needs a live connection: none of it is offered on [offline copies](OFFLINE_FILES.md), on a folder's search results from other folders, or while the server is unreachable.

## Rename, move and delete

Choose **Folder actions → New File** to create an empty file under an unused name. For text file types, the editor opens straight away when the server confirms the empty file’s version. If the filename is not an editable text type (such as an image or PDF), if a draft already exists at that path, or if the server supplies no version, the reader opens instead. Closing the editor leaves the new file on the server.

Use **New Folder** in a folder or in either destination picker. The server must still resolve the parent to the same path and the name must be free. The app creates just one directory.

**Select All** and **Deselect All** change only the rows visible at that moment. Both preserve marks hidden by the filter. The selection bar shows how many are hidden and requires a review before moving or deleting them. **Keep Only Visible Items** drops the hidden marks. **Review & Transfer** lists eligible files for download or copying to another server. Folders and links stay out of these batches.

Touch and hold a row in a folder for **Rename…**, **Move…**, **Select** and **Delete…**. Swiping a row left offers **Delete**. **Select**, also in the folder's actions menu, marks several rows; the bar at the bottom then moves or deletes them together, and **Select All** marks every row the folder is showing, so a filter narrows it. **Done** ends marking and stays on the bar however narrow the folder's column is; on an iPad it is the other items that go into the bar's **More** menu.

- **Rename** asks for the new name with the part before the extension selected. A name the folder already shows, or one the server could not take, is refused as you type, with the rule it breaks. The row shows its new name at once.
- **Move** opens a folder picker on the same server, starting at the folder the items are in with the folders above it one step back. Use **Folder Options → Show Hidden Folders** to change which folders are visible in the picker. A link to a folder is marked as one. A folder being moved, and a link to one, can't be opened and says why. **Move Here** is unavailable in the folder they are already in and inside a folder being moved, and says which. Its bar stops growing at the larger accessibility text sizes, so that the folders to choose from stay on screen. Where the destination already holds a name, you are asked once, before anything moves, whether to replace, keep both or skip, as for an [upload](TRANSFERS.md#names-that-are-already-taken); turning the question away leaves everything where it was. **Replace** is offered only between files and links: a folder is never replaced and never takes another item's place. The moved rows leave the folder at once, and marking ends when nothing marked is left.
- **Delete** always asks first, says how many items, and says when folders will go with everything in them. A link is deleted as a link: what it leads to is untouched.

If some items could not be moved, the message says how many were, and why the rest were not; a name taken in the meantime is left where it was. A move the connection drops part-way says how many items the server had confirmed, and those are treated as moved: their rows go, and what follows a move follows them. An item the server moved without its answer reaching the app shows in its new place when the folders are listed again, which they then are, but its favourites and unsaved edits are not carried over to it.

Favourites and recent files under something moved or renamed follow it, as do unsaved edits kept on the device; those under something deleted are removed, and so are unsaved edits for a file a move replaced. A deletion that leaves part of a folder behind forgets only what went whole: a favourite inside a folder that could not be emptied stays. Offline copies and saved search indexes are left as they are until they next update. The same folder open in [another window](IPAD.md#several-windows) lists itself again.

Names are told apart by their bytes, as the server tells them: two names that differ only in how an accented letter is written are two items, and marking, moving or deleting one never touches the other.

### What a deletion does on the server

- Each item is deleted as what the folder showed it to be. A name that holds something else by the time the deletion runs, such as a folder where you chose a file, is left alone and reported: agreeing to delete a file never empties a folder that has taken its name. Where the server did not say what a name was, it is deleted as long as it is not a folder.
- A folder is entered only if the server resolves it to exactly its own path at the moment it is opened. One that no longer does is left alone with everything in it, and reported. A link is removed by name, which never follows it. SFTP version 3 has no way to hold a folder open while removing inside it, so a folder swapped for a link in the instant between that check and a removal is not caught.
- Nothing is removed outside what you chose, and the folder holding it is checked the same way first.
- The rows leave the folder at once; a card shows the count as the server confirms removals, with **Cancel**. Cancelling stops new removals; up to 1,024 already sent may still be carried out. What had been removed stays removed: a deletion is not undone, and a stopped or interrupted one leaves a partial tree.
- What the server refuses is counted and the first refusal explained, such as a file this account may not delete, and the folders above it are left in place.
- A deletion under way when you leave the app is given up to five seconds to finish before the connection closes, then stopped. A message that waits for your return says how many items the server had confirmed deleted and to check the folder for the rest: a removal asked for and never answered may have happened too. Disconnecting stops it at once, as **Cancel** does, and says how far it got in a notice.

### What a move does

A move is a rename on the server (`posix-rename@openssh.com` where the server has it), so it takes the same time for a large folder as for a small file and never copies data. A server that keeps the two folders on different file systems refuses it, and the app says so; it does not fall back to copying and deleting. A folder cannot be moved into itself. On a server whose file system ignores case, changing only the case of a name is reported as taken. A move of many items still under way when you leave the app is given the same five seconds as a deletion; if it is stopped, a message that waits for your return says how many the server had confirmed moved, or for a rename whether the new name was confirmed.

### How fast

Removals are not sent one at a time. A folder's names are read ahead, every removal is sent as its name arrives, and up to 128 folders are emptied at once, so a folder of only files costs three round trips whatever it holds. A server that runs out of folder handles is given fewer at a time, down to one, and the folders it turned away are tried again, each once another folder has been dealt with and a handle is free: against OpenSSH held to a single folder handle, 301 folders and 450 files went in under half a second on loopback. One folder refused on its own, between others that open, is taken to be refused for some other reason: it is tried again as others finish and once more at the end, reported if it still won't open, and the rest of the deletion keeps its pace. Moves go 1,024 at a time, two round trips for each batch. Names already taken at the destination are then settled 64 at a time, each by its own item, when no move in the batch could touch another's source or destination or lies inside a folder another moves; otherwise one after another, in order. Each answer is kept as it arrives, so a connection lost while many are being settled still leaves every confirmed move accounted for. Measured in December 2026 on a MacBook Air (M3, 16 GB) with a debug build, against the OpenSSH fixture through `scripts/latency_proxy.py` at a 40 ms round trip (median of five):

| Operation | Time |
| --- | --- |
| Rename one file | 95 ms |
| Move 200 files to another folder | 153 ms |
| Move 200 files over older copies, replacing them | 466 ms |
| Delete a folder of 2,000 files | 681 ms |
| Delete 200 folders of 10 files each | 868 ms |
| Delete a tree six deep (1,365 folders, 4,096 files) | 2,334 ms |
| Save a 2 KB edit | 183 ms |
| Save a 2 KB edit to a file only its owner can read | 232 ms |
| Save a 2 MiB edit | 237 ms |

`scripts/benchmark-latency.sh` repeats these; see [the latency benchmark](DEVELOPMENT.md#latency-benchmark).

## Editing text files

A text file's reader has **Edit** (⇧⌘E; plain ⌘E is the system's Use Selection for Find). It is offered for any file the reader shows as text (plain text, Markdown, HTML, JSON, YAML, source code and the like), up to the 2 MiB the reader opens. It is not offered for:

- a file in which the reader hid a private key, since the text on screen is then not the file's;
- a file with a line longer than 32 KiB, such as a minified script;
- a file opened from a saved search index, which is read without the version a save is checked against: open it from its folder;
- a copy loaded earlier when the server can't now be reached, until a refresh succeeds;
- a file whose size and modification time the server did not report, since a save could not then tell whether someone else had changed it;
- anything that is not text, or that the reader could not show whole.

The document actions menu says which applies.

### The editor

**Editor Options** in the bottom bar offers line numbers, wrapping, **Go to Line**, a Markdown preview and **Save a Copy**. A copy needs a free name in the same directory. The draft and its original stay open. A copy uses a private staging file and an exclusive rename.

The editor covers the window, so nothing else in the app can take the place of unsaved text. It stays open, with what you have typed, when an iPad window is resized, even when the window changes between columns and a single stack. It uses the reader's source font, margins and syntax colours, so pressing Edit doesn't move the text.

- **Colours** follow typing after a short pause and are worked out away from the keyboard's thread; only the characters whose colour changed are touched. Files over the reader's highlighting limit are edited uncoloured.
- **Typing is taken as typed** in everything but prose: no autocorrection, capitalisation, smart quotes or smart dashes. Markdown and plain-text files (`md`, `markdown`, `mdown`, `mkd`, `txt`, `text`) get autocorrection and sentence capitals, and still no smart punctuation.
- **Return** keeps the line's indentation.
- **The row above the keyboard** has Tab, Undo and Redo, then the punctuation the keyboard keeps on its second and third pages: brackets, braces, `=`, `_`, `#`, quotes and the like for code and configuration, and Markdown's marks for `md` and `txt` files. Each key is at least 44 points wide. It scrolls sideways; the key at its end puts the keyboard away. On an iPad it takes the place of the system's shortcut bar. Touching and holding a key shows it large at accessibility text sizes.
- **Find and Replace** is the system's own, from the magnifying glass at the top, which works with the keyboard put away, or ⌘F.
- **Save** (⌘S, whether or not the text has the keyboard) writes to the server and stays in the editor. **Cancel** asks whether to save or discard when there are unsaved changes; with none it is **Close**. If you type more while a save you asked to close after is being sent, the editor stays open with what you typed.
- **Whether there are unsaved changes** is worked out from the stretch of text that edits have touched, never by reading the whole file, so a keystroke costs the same in a 2 MiB file as in a short one.

Lines wrap by default. Turn on **Line Numbers** to show the fixed gutter or turn off **Wrap Lines** to scroll horizontally. The editor remembers both settings. When there are no unsaved edits (and outside the **Saved** status right after saving), the subtitle shows the cursor’s line and column, plus **CRLF** or **BOM** where applicable. Use ⌘L for **Go to Line**, ⇧⌘S for **Save a Copy** and ⌘W to close.

<a id="full-screen-editing"></a>
**Full screen** (the arrows beside Find, or ⌃⌘F) hides the editor's bar and the status bar, leaving the text, the keyboard and two buttons at the top: **Save** (⌘S), greyed out while there is nothing to save, and **Exit Full Screen**. Escape exits full screen when Find is closed. The Close and Cancel buttons are in the bar. The editor opens full screen when its reader was, and they leave it together; see [full screen in the reader](READER.md#full-screen).

### What saving keeps

- **Bytes you didn't change.** A UTF-8 byte order mark is put back. A file whose every line ends in CR LF is edited with plain line feeds and saved with CR LF; one that mixes endings is edited exactly as it is. Saving without typing gives the server the same bytes.
- **Mode and owner.** The new contents are written to a hidden file beside the original (`.rf-upload-….part`, asked for as mode 0600 when it is created and again before its first byte, so readable only by your account until complete on any server that honours modes; unless the original can be read by its group and by everyone else as well, no byte is sent until the server has confirmed that mode, and the same holds for a file that has gone; if the server won't confirm it, an existing file is rewritten where it is instead, and one that had gone is not saved), given the original's owner and then its whole mode, set-user-ID and set-group-ID bits included, and renamed over it in one step, so other readers see the old file or the new one and never part of each.
- **A file that can't be replaced that way** is rewritten where it is: when the folder takes no new file, or the copy could not be given the original's owner or its whole mode. The folder is checked once more as the file is opened for that, and a folder that now leads somewhere else stops the save with nothing written. That keeps the file's identity and links, but is not one step: a connection lost part-way leaves some of each, which the editor reports as an interrupted save, to be saved again.
- **A file that had gone**, put back with **Save Anyway**, is readable and writable by your account only (mode 0600). What its mode was is no longer there to ask, and the server's default could show the text to people who could not read it before. A server that won't confirm that mode for the new file gets none of the text: the editor says the server wouldn't keep the new file private to your account, and your text stays in the editor.
- A file whose mode allows nobody to write it is not saved over.

### If the server's copy changed

The file is looked at before a byte is sent and again when every byte is there. If its size or modification time is no longer what you opened, the editor says **This file changed on the server** and you can **Compare Changes**, **Save a Copy**, replace the version reported by the server or keep editing. Comparison reads the server again and shows changed lines beside their numbers. Large changes are shown as replacement blocks, limited to 500 displayed changes. Replacement checks the version again. A file that has gone asks **Save Anyway**, which requires the name to remain unused.

The version the editor then holds is the one read from its own copy as the last byte went in, whether that copy was renamed into place or the file was rewritten where it is, not from a look at the name afterwards, so a file someone else puts there a moment later is not mistaken for yours. If the server did not report that version, or a save was cut off, the editor keeps the version it had. The next save then asks before replacing if the file is no longer that version, saying that it may be your own earlier save that changed it; if the file still has the size and modification time the editor holds, the earlier save is taken not to have reached it and nothing is asked. Those two are all a server reports of a file, and most give the time to the second, so a change of the same size within the same second is not seen, here or at any other save.

In **Compare Changes**, choose **Load Server Copy** and confirm to discard the local draft and use the verified copy shown in the comparison. The reader and editor both adopt its contents, including its original line endings and byte order mark. The next save checks against that version. **Keep Editing** leaves your draft intact.

Limits of that check, which SFTP version 3 cannot improve on: a change in the instant between the second look and the rename is not seen, and a rewrite that keeps the size within the same second as the last one looks unchanged.

### Unsaved changes kept on the device

Two seconds after typing pauses, whenever the editor closes without discarding, and whenever the app leaves the foreground, unsaved text is kept in the app's private storage: protected while the device is locked, excluded from backups, at most 24 files and 30 days. If the text can't be written there, for example because the device is full, the editor says so until a later attempt works. The next time you press Edit on that file, the reader asks whether to restore or discard it. Restored text is saved against the version it was typed over, so a file changed in the meantime still asks before it is replaced. Saving, discarding, removing the connection, or editing the connection's host, port, account or jump host removes what was kept (changing only its display name, starting folder or SSH key keeps drafts). What was kept follows a file that is renamed or moved in the app, and goes when the file is deleted in the app, so a file later made at the same path is never offered another's text. Nothing is kept for a file you only looked at.

## Checked on devices

By hand on 5 December 2026, on an iPhone 17 Pro and an iPad Pro 11-inch (M5) with iOS 27.2.1 and a signed Release build, against a disposable OpenSSH server over a link held to 2 Mbit/s and 300 ms:

- **A save locked as it started** said it was not saved. The server's file was unchanged, with a hidden `.rf-upload-….part` copy left beside it.
- **A move of 200 files cut by Airplane Mode** left 64 moved and 136 where they were on the iPhone, and none lost. On the iPad all 200 had been moved.
- **A deletion of about 6,500 items locked as it started** stopped at 525 on the iPad and said nothing, because its notice had come and gone behind the lock. It now leaves a message that stays until it is read, which was seen on the iPad with earlier wording.
- **Unsaved text** came back after a lock and a force quit.

What has not been tried on a device or a real server is in [manual acceptance](MANUAL_ACCEPTANCE.md), step 18.

## Limits

- Atomic replacement gives the file a new identity: other hard links keep the old contents, and ACLs or extended attributes are not carried, since SFTP version 3 cannot read them.
- A save cut off by a lost connection can leave its hidden `.rf-upload-….part` file behind.
- On a server without `posix-rename@openssh.com`, a save moves the old file aside, names the new one and then removes the old one. A connection lost between the first two steps leaves the original under a hidden `.rf-upload-….old` name beside it and the file's own name empty. The editor still holds your text, reports that the file is no longer on the server, and **Save Anyway** puts it back as a new file: mode 0600, owned by your account. The hidden `.old` file keeps the previous contents, mode and owner, and is left for you to remove or restore.
- Set-user-ID and set-group-ID bits are kept where the server lets your account set them; where it does not, the file is rewritten in place, and the server decides what a write does to them.
- There is no undo for a rename, a move or a deletion, and no trash.
- To rename or move a file, return to its folder.
- Verified against OpenSSH in the repository's fixture. Other servers are untested for these operations; see [server compatibility](SERVER_COMPATIBILITY.md).
