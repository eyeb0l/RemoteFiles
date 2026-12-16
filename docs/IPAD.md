# iPad workspace

<img src="screenshots/ipad/workspace.png" width="840" alt="RemoteFiles on iPad with the library, folder list and reader visible together">

*Passing iPad Pro simulator UI journey using bundled demo files.*

When both size classes are regular — an iPad window or an unfolded iPhone Duo — RemoteFiles uses three native split-view columns:

- **Library:** favourites, connections and recents, with Settings in the toolbar, Add Connection beside the Connections heading, and Offline Files and Downloads in the bottom bar.
- **Folder:** the selected folder, with search, sorting, a title menu of its ancestors and a Previous Folder button for nested navigation.
- **Reader:** the selected file, with Find, Rendered/Source and Headings in its bottom bar, plus document links and export actions. Rendered Markdown stops at a comfortable line length in wide windows.

Opening another file replaces the preview while keeping its folder mounted. Selecting a new folder clears the old preview. Opening a recent file shows its containing folder alongside it. The sidebar toggle and native column sizing let the system accommodate smaller windows.

A window too narrow for three columns, such as an unfolded iPhone Duo, slides the library — and in portrait the folder too — over the reader. While no folder is chosen the library opens itself, so the window never starts on two empty placeholders. Choosing a folder closes a library overlay and leaves the folder; opening a file closes the overlays covering the reader. Columns that sit side by side are never closed. The app detects overlays by comparing column frames, since SwiftUI’s requested visibility does not tell it whether a column is tiled or overlaid. When the window widens again, the columns closed this way come back if they fit.

A compact width or height, such as a folded iPhone Duo or a landscape iPhone, uses the existing stack navigation. The layout follows size classes, not the device idiom. Both layouts use the same route state, so the current folder and file stay put when the window changes size or the device folds or unfolds.

Editing or deleting the visible connection clears its selected routes so old-server content is not shown under changed settings. Disconnect closes that server; when it was the only one connected, all columns return to their initial state ([several servers at once](#several-servers-at-once)). Backgrounding retains the window's location and closes its browsing connections. An edit leaves the keys other connections use unlocked. Demo uses the same workspace without contacting a server.

Thirteen journeys are written for the iPhone and fail on an iPad ([which, and why](AUTOMATED_ACCEPTANCE.md#ui-journeys-on-an-ipad)). Simulator results do not establish physical iPad, iPhone Duo or Stage Manager behavior. On a physical iPad the workspace, rotation, Stage Manager, Split View and two windows passed by hand ([18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)); an iPhone Duo has not been tested.

## Several servers at once

Opening a second server leaves the first connected. Each server has its own SSH connection, so the library shows every connected one with its green mark, and going back to a server needs no new handshake: its folders list and its files open as they did a moment ago.

Each server also keeps its place. Choosing another connection in the library parks the folder, the folders you came through and the file you had open; choosing the first connection again returns to them. Choosing the connection that is already on screen goes to its starting folder, and a favourite or a recent file always goes where it says. A server's place is forgotten when it is disconnected, edited or removed, and when you enter or leave Demo. The stack on iPhone keeps the connections open in the same way, though going Home there leaves a server's folders as it always did.

**Disconnect**, in a connection's menu in the library or in a folder's or document's actions, closes that server and leaves the others connected and where they were; its key locks unless another connected server or a transfer under way uses it. When the window has no other server connected, its sessions close, queued transfers stop and keys unused by other foreground windows lock. **Disconnect All**, offered in the library while more than one server is connected, does that at once.

Adding a connection leaves the servers already connected as they are. Editing or removing one, or forgetting a host key, still ends every server's session, as it did when there was only one: the server on screen reconnects, and the others when chosen.

A window keeps at most six servers connected. Opening a seventh closes the one used longest ago, which reconnects when it is next opened; a server an offline save is reading from is never the one closed. Going to the background closes that window's browsing connections. Returning reconnects the server on screen. The others reconnect when chosen, each still where it was.

Connections are per window, so two windows on one server use two connections. [Uploads and copies between servers](TRANSFERS.md) and downloads use connections of their own.

On an iPad Pro 11-inch (M5) Simulator (iOS 27.2), two connections to a loopback OpenSSH server showed Connected together, and the first returned to its subfolder and open file. On a physical iPad Pro 11-inch (M5) and a physical iPhone 17 Pro, two connections to an OpenSSH server over Tailscale showed Connected together, before and after a 96 MiB file was copied from one to the other ([session](REAL_SERVER_ACCEPTANCE.md#21-november-2026-transfers-on-ipad)); returning to a parked subfolder and open file was not repeated there.

## Several windows

Each window browses on its own connections and has its own folder, reader and search. They share one library: a connection, key, favourite or recent added, changed or removed in one window appears in the others, and no window saves an older copy of the library over a newer one. Trusted host keys and reading history are shared the same way, so a host whose trust is reset in one window must be accepted again in every window. A connection edited or removed in one window closes its folders and readers in the others, as it does where it was edited. Downloads, offline files and saved search indexes were already shared. Editing or removing a connection, or forgetting a host key, interrupts only the downloads it affects, in every window; entering Demo in one window leaves the others' downloads running ([Downloads](DOWNLOADS.md#background-behavior)).

Windows on the same library share editor drafts and unlocked SSH keys. Demo drafts stay separate. When a window disconnects or goes into the background, keys in use by another foreground window stay unlocked. The last window to enter the background locks them all. If saving a library change fails, the window shows the last saved library and reports the error.

## Keyboard shortcuts

With a hardware keyboard, open the iPad menu bar (swipe down from the top, move the pointer there or press Globe-M) to see these shortcuts. iPadOS 26 replaced the list that holding ⌘ used to show. They act on the folder and reader on screen, in the workspace and the stack alike; a command that doesn't apply there is greyed out.

| Shortcut | Command | Menu |
| --- | --- | --- |
| ⌘F | Find: opens Find in Document (in Source for HTML and SVG) | Edit › Find |
| ⌘G / ⇧⌘G | Find Next / Find Previous while Find is open | Edit › Find |
| ⇧⌘F | Search Folder: focus the folder's search field | Edit |
| ⌥⌘U | Show Source / Show Rendered | View |
| ⌃⌘F | Enter or Exit [Full Screen](READER.md#full-screen) for a text file, in the reader and the editor | View |
| ⇧⌘E | Edit Document: opens the [editor](FILE_MANAGEMENT.md#editing-text-files) for a text file | Edit |
| ⌘S | Save, in the editor | Not listed |
| ⌘L / ⇧⌘S / ⌘W | Go to Line / Save a Copy / Close in the editor | Not listed |
| ⌘P | Quick Open. Use ↑ and ↓ to choose a result, Return to open it or Escape to cancel | Go |
| ⇧⌘. | Show or Hide Hidden Files | View |
| ⌘R | Refresh Document | View |
| ⇧⌘R | Refresh Folder | View |
| ⌘[ | Back: Previous Folder in the workspace, or the previous screen in the stack and Offline Files | Go |
| ⌘↑ | Enclosing Folder | Go |
| ⇧⌘J | Headings | Go |
| ⌥⌘L | Downloads | Go |
| ⇧⌘O | Offline Files | Go |
| ↓ / ↑ | Select Next / Select Previous row in the folder or its search results | Not listed |
| Return | Open Selection, as tapping the row would | Not listed |
| Escape | Close Find, whether or not its field has focus; with Find closed, Exit Full Screen | Not listed |

Find, Find Next and Find Previous are the system's own Edit › Find items, which the app answers for the reader on screen; Find and Replace and Use Selection for Find stay unavailable. In the Find field, Return moves to the next result and Escape closes Find. In Offline Files, the Find bar’s Done button is also the native cancel action, so Escape closes Find before the Mac sheet can dismiss itself. The live reader uses the root’s Escape key command. Opening Headings relinquishes Find-field focus and withdraws its cancel shortcut; dismissing Headings registers that shortcut again and restores a native Escape responder in the open Find bar, preserving its query and results. Cmd-F returns editing focus to the query. This keeps successive Escape presses with Headings, then Find, then the enclosing sheet. Offline copies support every reader shortcut except Refresh Document, since updating a saved copy needs a connection and is chosen in Offline Files. In Offline Files, Escape closes an open Find and otherwise closes the sheet as before. Focused values published inside that sheet never reach the scene's commands, so its shortcuts (⌘[, ⌘F, ⌘G, ⇧⌘G, ⌥⌘U, ⇧⌘J and Escape) are key commands installed on the sheet while it shows. Each presentation registers its actual UIKit controller after it appears and owns its reader/navigation actions separately. The focused scene identifies the command window; on Mac, multiple scenes can each retain a key UIKit window, so the last window-key notification alone cannot identify the foreground workspace. This keeps Escape and reader shortcuts attached to the correct sheet when switching windows. The menu bar observes the same actions for Back, Show Source/Rendered and Headings, and the system Find items act on its reader too. Menu availability and the source title update as you navigate, switch modes or find matches; Refresh Document remains unavailable for saved copies. While a sheet such as Downloads, Headings or a folder's search index is open, the reader and folder beneath it ignore shortcuts.

![Offline Files View menu with Show Source available and Refresh Document unavailable](screenshots/offline/ipad-view-menu.png)

### Selecting rows with the arrow keys

Down selects the folder's first row and Up its last; each press then moves one row and the list scrolls to keep the selection visible. Return opens the selected folder or file, beside the folder in the workspace and pushed onto the stack on iPhone, and the selection stays when you come back. The keys also walk filtered rows and Subfolders or Contents search results, where Return opens a PDF match at its page as a tap does. The selection is a highlight with the VoiceOver Selected trait; taps and context menus are unchanged.

A text field keeps the keys it edits with: while the folder's search field or the reader's Find field is being edited, the app's own arrow and Return commands stand aside, and Escape ends editing so that they act again. An alert, menu or picker shown over the window keeps Escape, Return and the arrows too.

Tab moves keyboard focus between the library, the folder's search field and the folder's rows (or its subfolder results), and Shift-Tab goes back. In a window too narrow to show the library, or in portrait, it moves between the search field and the rows. In the library and the folder, the arrows then move that focus and Return opens the focused row: this is iPadOS's focus, not the app's selection, and it keeps the arrows and Return until it leaves. Escape doesn't clear it; a tap does, and the arrows and Return go back to the app's selection. UIKit had put the folder's rows in the search field's focus group, as its results, so Tab stopped at the field; the rows and subfolder results now have a group of their own (`ownFocusGroup()` in `FolderView.swift`). Down in the search field therefore no longer moves into the rows; Tab does.

Escape, Up, Down and Return are UIKit key commands on the window's root view controller (Escape is also on the Offline Files sheet, and Quick Open and the editor attach their own presentation-scoped commands while their actions are available and no text is being composed), so they don't appear in the menu bar. They ask for priority over system behaviour, since the iPad focus engine otherwise takes the arrows to focus the sidebar, and decline as each key arrives while anything else is presented. XCTest types Return and Escape as text instead of sending hardware key presses, so UI tests cover the arrow keys, and opening and Escape were checked on iPhone and iPad simulators with hardware key events. UIKit registers the app's shortcuts with the system only while a hardware keyboard is attached. XCTest attaches a new virtual keyboard for each key it sends, and sends the key at once. So in UI tests, the first ⌘F, ⌘G or ⇧⌘G after launch reaches SpringBoard, which registers those keys too, and does nothing. Other shortcuts reach the app. UI tests therefore start with another shortcut, and check that it acts. A keyboard that is already attached when the app starts is not affected: on a physical iPad, with the Mac's keyboard through Universal Control, ⌘F worked as the first shortcut after launch ([investigation](CI_HISTORY.md#9-november-2026-first-shortcut-after-launch), [18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)).

### Known differences on a physical iPad

Checked on iPadOS 27.2.1, first with the Mac's keyboard through Universal Control, which iPadOS
did not list as a hardware keyboard ([18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)),
then with a wired keyboard and a log of each key press and focus change
([follow-up](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-follow-up)), and again with the wired
keyboard once Tab reached the library and the folder's rows:

- The first time Tab enters the folder's search field, SwiftUI presents the search, and when that
  animation ends, about 0.3 seconds later, it makes the field first responder. If Tab has already
  moved on, focus comes back to the field once; pausing, or pressing Tab again, moves on. The call
  comes from the presentation's animation completion, not from the app, and later visits don't do
  it. Seen with a wired keyboard on 18 November, with a log of each key press, focus change and
  the caller of each first-responder change.
- The reader is not a Tab stop: its web content offers nothing UIKit's focus system can move to.
- Return doesn't leave the search field.
- A focused row's frame starts under the library, at the window's left edge, because the folder
  column's cells extend beneath it. Through Universal Control its focus ring was drawn that wide;
  with the wired keyboard the focus highlight stayed within the folder column.
