# Folder transfers

In builds with **Folder Transfers**, open a [saved connection](CONNECTIONS.md) and finish any host key or unlock checks. Demo doesn’t offer folder transfers.

**Hidden files are included** even with **Show Hidden Files** off. Check for private files before uploading. Both directions include all subfolders, even empty ones, and skip symbolic links and special files.

Track either transfer in **Folder actions → Folder Transfers** or **Downloads → Folders** on Home.

## Download a folder

1. Touch and hold a folder on the server and choose **Download Folder…**. Or use **Folder actions → Select**, mark just that folder and choose **Review & Transfer → Download Folder…**. Links to folders don’t offer this action.
2. Check the server and path, then tap **Download Folder**.
3. When the row in **Folders** says **Downloaded**, tap **Save to Files** and choose where to save a copy.

RemoteFiles keeps its protected copy. Files there keep the modification date reported by the server, to the second. If the server doesn’t report a usable date, a file has the date it was saved. Folders always do. For offline reading in the app, use [Keep Folder Offline](OFFLINE_FILES.md).

## Upload a folder

1. At the destination on the server, choose **Folder actions → Upload Folder…** and pick one folder in Files.
2. Check the path and tap **Upload Folder**. RemoteFiles makes a protected copy on this device before creating the remote folder. Retries use that copy even if the originals change. It’s deleted once [every file is confirmed](#storage-and-limits).

With `/inbox` open, picking `Reports` creates `/inbox/Reports`. That name must be free. There’s no merge, **Replace** or **Keep Both**. **Retry** keeps the same path. Resolve conflicts on the server or rename the local folder and choose it again.

Avoid other writes to the destination. Without hard links, a file created between the [last check and the rename](TRANSFERS.md#names-that-are-already-taken) can be replaced. SFTP also can’t prevent a swap between checking and removing a temporary file.

## Pause, cancel or retry

One folder runs at a time across windows. Keep a RemoteFiles window in the foreground. Leaving the last window, switching it to Demo or disconnecting the server interrupts work. Locking can interrupt access to protected files. Nothing restarts automatically.

- While RemoteFiles prepares a download or upload, you can only **Cancel**. If preparation stops early, choose the folder again. Use **Remove** first if prompted. Once preparation finishes, **Pause** and **Resume** are available in **Folders**.
- **Cancel → Cancel Transfer** stops work and keeps downloaded files. Uploaded files, partial files and hidden recovery markers can remain on the server. Leave the markers in place for retry.
- Once stopped, use **Open Connection** if needed, then **Retry** when offered. A change to the saved connection, server key or jump host key requires a new transfer.
- Check the failed and skipped counts. **Retry** or **Retry Failed** keeps completed files and tries failed and unfinished work again. Skipped items don’t prevent export. Failed or unfinished downloads stay private.
- If a file changed on the server after the folder was listed, retrying usually can’t download it. Start a new folder transfer to get the current version.

## See what happened to each file

Tap a transfer in **Folders** to open **Transfer Results**, available once preparation finishes. Every file is in one group:

| Group | What it holds |
| --- | --- |
| **Failed** | Files and folders that couldn’t be transferred, each with its reason |
| **Unconfirmed** | Uploaded files the server didn’t confirm. [Review them](#unconfirmed-uploads) before anything else can be sent |
| **Skipped** | The number of links and special files left out. Their names aren’t recorded |
| **Not Finished** | Files and folders still waiting or under way |
| **Completed** | Files that are done |

Folders are listed only until they’re complete. Each group shows 100 items at a time. Tap **Show More** for the rest. While a transfer runs, results refresh every few seconds, and a file waiting for another attempt stays in **Not Finished**.

**Retry Failed** appears once something has failed and no upload is unconfirmed. Results close when the last RemoteFiles window leaves the foreground and load again when you return.

## Unconfirmed uploads

After a lost reply, **Retry** and **Resume** alone can’t accept an unconfirmed file or remove its temporary copy. **Review Unconfirmed Files…** uses local records to show the destination, names and how much the checks could read from the server.

- **Check final file** compares every byte, and checks that modification times don’t change meanwhile. An identical file can count as a verified match even if someone else wrote it. A temporary file must match in full before removal.
- **Temporary file only** requires the final name to be free. Even an identical final file blocks recovery. A temporary file can be empty or shorter. Every byte must match the start of the protected copy before removal.

If you agree, turn on **I agree** and tap **Check Files and Continue Upload**. Consent covers one attempt. Failed checks block recovery. Sending remaining files after confirmation requires hard links at the destination.

## Storage and limits

| What counts | Limit |
| --- | --- |
| Transfers in **Folders**, including finished and unfinished work | 100 |
| Downloads and staged uploads on this device | 64 GiB total |
| One file | 16 GiB |
| Contents of one transfer | 100,000 items including skips, 64 levels of subfolders |
| Names and relative paths | 255 UTF-8 bytes per name, 4,096 per relative path |

Allow an extra 1 GiB free plus room for exports. Long paths can hit the 16 MiB limit on a single server listing. Backslashes, conflicting names and upload names starting with `.rf-upload-` can stop a transfer.

Once every file in an upload is confirmed, RemoteFiles deletes its protected copy, even if it skipped links or special files. Your original folder isn’t touched. The row and its list of file names stay on this device until you choose **Remove**. A finished upload without its copy counts towards the 100 transfers, but not the 64 GiB. If the copy can’t be deleted, the row says so and RemoteFiles tries again when you return to the app. Any other upload keeps its copy for **Retry**.

**Remove** in **Folders** deletes the app’s copy and history, leaving exports and server files alone. If local removal fails, open **Folders** to review the warning in that window. Choose **Remove** again to finish deleting the local files.

Deleting a connection removes its folder uploads, including any staged copies, and lets you choose whether to keep its downloads. This includes transfers made under earlier display names if all other connection settings still match. You can still export completed downloads you keep. Remove copies made with different connection settings separately from their lists.
