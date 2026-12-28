# Real Mac server acceptance

What has passed on physical devices against a real OpenSSH server, how to run it again, and what is
still unchecked. The steps are in [manual acceptance](MANUAL_ACCEPTANCE.md), and the
[device lab](DEVICE_LAB.md) runs what can be automated. The full session logs, with each run's byte
counts and timings, are in this file's [history](https://github.com/eyeb0l/RemoteFiles/blob/181d7fb/docs/REAL_SERVER_ACCEPTANCE.md).

## Setup retained for use

Two device keys are authorised for the MacBook account's Remote Login service. Each private key was
generated in the app and stays in that device's Keychain.

| Device | Saved connection | Identity | Tag in `~/.ssh/authorized_keys` |
| --- | --- | --- | --- |
| iPhone 17 Pro | My MacBook | RemoteFiles iPhone - MacBook | `remotefiles-iphone-macbook` |
| iPad Pro 11-inch (M5) | My MacBook (iPad) | RemoteFiles iPad - MacBook | `remotefiles-ipad-macbook` |

- Each entry uses `restrict` and a forced `/usr/libexec/sftp-server -R -d DIRECTORY` command: the
  RemoteFiles checkout for the iPhone, a fixture folder for the iPad. That forces read-only SFTP and
  disables the shell and forwarding. The starting directory is **not** a filesystem jail: the
  account's other readable files remain readable.
- To revoke a device, remove only the line with its tag. Deleting the app's saved connection does
  not revoke it.
- Nothing else was changed for this: no SSH host keys, tailnet policy or router ports.

## Repeatable checks

`RealServerUITests` skip ordinary test runs. Enable them with
`TEST_RUNNER_REMOTEFILES_REAL_SERVER=1`. The initial journey also requires
`TEST_RUNNER_REMOTEFILES_REAL_HOST`, `..._USER`, `..._DIRECTORY` and `..._FINGERPRINT`, which reach
the runner without the `TEST_RUNNER_` prefix. Never pass private keys or passwords through these
variables. `testRelativeLargeAndMissingImages` reads the first three too when it has to create its
"Image checks" connection, to the [image fixtures](REMOTE_IMAGES.md#verification) in the
`.test-server/remote-images` folder of that directory. `testLocalNetworkDeniedAndRestored` connects to
the same folder and takes its host from `TEST_RUNNER_REMOTEFILES_LAN_HOST` and `..._FINGERPRINT`.

Build the signed Release test target with `ENABLE_TESTABILITY=YES` as described in
[READER_PERFORMANCE.md](READER_PERFORMANCE.md), then run one test with
`xcodebuild test-without-building -only-testing:RemoteFilesUITests/RealServerUITests/TEST_NAME`.
The refresh check needs its fixture reset to revision 1, then changed to revision 2 once
`REMOTEFILES_READY_FOR_SERVER_UPDATE` appears in the test log.

The transfer journeys use a throwaway OpenSSH server instead, which the
[device lab](DEVICE_LAB.md#suites) sets up.

For Instruments on the iPad:

- `xctrace` lists the device as offline until `xcrun devicectl device info ddiServices` has run.
- The SwiftUI template saved empty CPU, hitch and update tables, with or without Allocations. The
  Animation Hitches and Allocations templates recorded normally.
- Instruments writes its raw trace to the Mac's temporary folder whatever output path it is given.
  A 180-second recording passed 19 GB; keep hitch recordings to 60 seconds.

## Cellular and Tailscale evidence

`scripts/test-cellular-tailscale.py` runs one `RealServerUITests` method on a cabled iPhone and
records, on the Mac, which path its SSH traffic took. The cable carries only the Xcode test session;
the app's traffic uses the phone's own network.

Before running, turn the iPhone's Wi-Fi off in Settings (Control Center only disconnects it for a
while), turn off Personal Hotspot, connect the cable and open Tailscale on the phone. The saved
connection must use the Mac's MagicDNS name or Tailscale IP. Export the
`TEST_RUNNER_REMOTEFILES_REAL_*` variables a test needs, then run:

```sh
/usr/bin/python3 -B scripts/test-cellular-tailscale.py --device DEVICE_UDID \
  --output NEW_DIRECTORY --build
/usr/bin/python3 -B scripts/test-cellular-tailscale.py --device DEVICE_UDID \
  --output ANOTHER_NEW_DIRECTORY --manual
```

The first form runs `testSavedConnectionReopensRealProject`. `--manual` samples while you drive the
phone, for checks such as interrupting the network; `--help` lists the rest. Record the screen with
QuickTime (New Movie Recording, iPhone as the camera), because iPhone Mirroring needs the phone's
Wi-Fi.

A DERP relay route counts as cellular-consistent but is weaker evidence than a direct route to a
carrier address, which `--require-direct` demands. If the route stays relayed, run `tailscale ping`
from the Mac to another peer and read the `tailscale status` health warnings. A relay to every peer
means the Mac is the cause, not the carrier: on 30 October its Tailscale reported "The MagicSock
function ReceiveIPv4 is not running", and restarting Tailscale cleared it.

Passed on the iPhone 17 Pro (iOS 27.2) on 30 October 2026, over 5G with Wi-Fi off: the saved
connection reopened, listed the real project and rendered a report, once over a relay and once with
every sample on a direct route to an O2 UK address. The [31 October](#31-october-2026-iphone-session)
and [18 November](#18-november-2026-ipad-follow-up) sessions added interruption, handoff and the iPad.

### Still outstanding over cellular

- A changed-file refresh (`testRealServerBrowseAndRefresh`) over a recorded cellular path.
- A recursive search during network loss.
- Handoff between Wi-Fi and cellular with a reader left open, or without Tailscale, which keeps the
  tunnel address the same.
- Use away from home, while moving between cells or in weak signal.
- On the iPhone, background transfers, locking and relaunch over a recorded cellular path. The iPad
  passed the first two.
- Uploads and copies between servers.
- Carriers other than O2 UK. One that blocks UDP or uses harder NAT may only ever relay.
- Timings: nothing compares relayed or direct cellular with Wi-Fi.

## 22 September 2026 first connection

The iPhone 17 Pro created its key and connection through the app, matched the displayed Ed25519
fingerprint with the Mac's `/etc/ssh/ssh_host_ed25519_key.pub`, browsed the real project, opened a
report and showed its new contents after the file changed on the Mac and was refreshed. A fresh
launch reopened the saved connection. No remote write was attempted: read-only access here is the
server's restriction.

On 23 September, two more journeys passed. Declining Local Network permission blocked a LAN connection
before host trust, and turning it on in Settings let **Try Again** connect
(`testLocalNetworkDeniedAndRestored`). Three seconds after the app went to the background, the server
had no SSH socket from it, and on return the reader showed a file changed meanwhile without a manual
refresh. The device lab now runs that journey
(`testTransferServerDocumentChangedInTheBackgroundIsReadAgainOnReturn`).

## 31 October 2026 iPhone session

iPhone 17 Pro (iOS 27.2), signed Release builds from
[PR #46](https://github.com/eyeb0l/RemoteFiles/pull/46), over Tailscale. The demo UI journeys passed
28 of 29; the other pastes an RSA key, which the test runner can't do on a device
([why](KEY_SUPPORT.md)). Passed by hand:

- **PDF navigation:** live and saved-index results opened at the matching page; a mid-page position
  survived Back, relaunch and rotation; a replaced file opened at the top.
- **Managed downloads:** transfers continued in the background; a queued one waited for the app.
  System cancellation, lock, force quit and Disconnect each offered Retry. A finished file matched
  the server's SHA-256.
- **Save Original:** the saved PDF matched the server's SHA-256; cancelling kept the reader usable.
- **Offline file:** opened in Airplane Mode after Disconnect and relaunch; Share Original matched
  byte for byte; an interrupted update kept the old copy; removal left the server's file alone.
- **Offline folder:** nested and empty folders, hidden files excluded, links counted, updates with
  added, deleted and edited files. A failed update kept the previous snapshot, and a folder past the
  16-level limit published nothing.
- **Offline links:** sibling, nested, parent and heading links and the Back position. Links that
  can't be followed each explained why.
- **Keys:** encrypted RSA 3072 and Ed25519 files imported with the expected fingerprints and exported
  byte for byte. Cancelling saved nothing, and the passphrase was asked for again after relaunch.
  These keys were never authorised, so the server rejected them as expected.
- **Appearance and accessibility:** selection and copy, panning, light and dark, the largest text
  size, Reduce Motion, Reduce Transparency, VoiceOver reading, the Headings rotor and focus return.
- **Interruption over a direct cellular route:** a refresh interrupted by Airplane Mode showed an
  error within seconds and kept the previous copy; the next refresh worked.
- **Wi-Fi/cellular handoff over Tailscale, in both directions:** a download in progress stalled for a
  few seconds and completed, and browsing worked after each switch.

The session found that transfers didn't notice a dead network and that a run of offline links could
use up the preview limit. Both are fixed ([PR #47](https://github.com/eyeb0l/RemoteFiles/pull/47),
[what holds a preview now](OFFLINE_FILES.md#storage-and-lifecycle)).

## 2 November 2026 download resume

iPhone 17 Pro (iOS 27.2), a signed Release of `64495cf`, a 120 MiB random file. The network route was
not recorded. Each finished download was compared with the server by SHA-256.

- After Airplane Mode, the download failed within about a minute and Retry continued from the kept
  bytes. With the file replaced meanwhile by one of the same size, Retry started from zero and
  matched the new file.
- After a force quit the row showed **Interrupted** with the kept amount, and Retry continued.
- A download locked on finished in the background, so that run didn't exercise resuming.

## 7 November 2026 media and certificate pass

iPhone 17 Pro (iOS 27.2), a signed Release of `73c2359`. Photo and video viewing, certificate
previews and hidden private keys showed no problems. The tester reported the checklist as a whole
rather than item by item. It covered the photo viewer's gestures, video controls and full screen, a
saved video in Airplane Mode, each certificate state and each way of hiding a key. A video that
relies on 90-degree rotation metadata appeared upright, and VoiceOver read a hidden key's dots as a
count. Reduce Motion wasn't on the checklist.

## 18 November 2026 iPad session

The first session on the iPad Pro 11-inch (M5) (iOS 27.2.1), over Wi-Fi with a direct Tailscale
route, on `d883793` and then `a3344ae`.

**Automated.** The hosted core suite's physical-only checks passed:
`testTrustStoreWritesUseCompleteFileProtection`, `testDeviceKeychainPersistenceAndAccessibility` and
`testBiometricKeychainItemIsStoredWithoutPromptingAndRemovable`. Ten failures in the shared stores
([cause](CI_HISTORY.md#18-november-2026-shared-stores-on-a-device)) and seven in reading positions
([below](#18-november-2026-ipad-follow-up)) were fixed. Of the demo UI journeys, 22 failed, most of
them [written for the iPhone's stack](AUTOMATED_ACCEPTANCE.md#ui-journeys-on-an-ipad). After a real
Face ID enrolment change, a stored key was refused with `biometricsUnavailable`
(`testSimulatedEnrolmentChangeInvalidatesTheStoredKey`).

**Passed by hand:**

- **Workspace and windows:** three columns, rotation, Stage Manager down to the stack and back, Split
  View and Slide Over, each keeping the folder and file. Two windows stayed independent; a new
  favourite and a renamed connection reached the other window.
- **Accessibility:** the same checks as the iPhone, in both orientations, and VoiceOver reaching and
  closing the library overlay in a narrow window.
- **Contents search:** snippets, the hidden-file choice, results kept while reading, an edited file
  found on refresh, cancellation on backgrounding and Disconnect, and the 500-file limit's message.
- **Offline files:** position, Find, Headings and image zoom after relaunch in Airplane Mode; Share
  Original byte for byte; every link case and eight link hops in a row. A saved folder removed in one
  window while another updated it never reappeared.
- **Locked-file protection:** with the iPad locked, copying the trust file, library, offline index and
  three saved originals out of the app's container failed each time with `EPERM`. Unlocked, the same
  six copies succeeded.
- **HTML reading position:** scripts and remote resources blocked; the position kept through rotation,
  text size and window resizing, and interrupted correctly by touch, keyboard and VoiceOver.
- **Changed host key:** a disposable server's replaced key showed **Host Key Changed** with both
  fingerprints and only **Reset Saved Trust**. The server logged each connection closed before
  authentication.
- **Media:** H.264/AAC in MP4 and MOV, HEVC, a rotated video, M4A, MP3, WAV, FLAC, AIFF and ADTS AAC,
  with full screen.
- **Keyboard, through Universal Control:** ⌘F as the first shortcut after launch, then ⌘G, ⇧⌘G,
  Escape, ⌥⌘U, ⇧⌘J, ⇧⌘F, the arrows, Return, ⌘[, ⌘↑, ⇧⌘R, ⌘R, ⇧⌘., ⌥⌘L and ⇧⌘O; shortcuts were
  ignored under a sheet. [iPad](IPAD.md#known-differences-on-a-physical-ipad) lists the differences.

## 18 November 2026 iPad follow-up

The same iPad, on `80ef359` to `4a050d8`.

- **Reading positions:** the seven failures passed after three fixes. Textual sampled its reading
  anchor in the empty margin beside a centred column ([provenance](../Vendor/Textual/UPSTREAM.md));
  WebKit's desktop content mode ignored the reader's text size ([details](HTML_PREVIEWS.md)); and one
  test's fixture was too short for an iPad window. On a simulator the return from Source once landed
  about 88 points away. That did not recur in 36 runs, and its cause was never found.
- **Cellular:** with Wi-Fi off, the iPad's own data reached the Mac through a Tailscale relay in every
  sample. The folder, report, Back and Refresh worked, and Airplane Mode during a refresh left the
  previous copy readable and labelled.
- **Managed downloads over cellular:** a 120 MiB transfer continued in another app, with a Live
  Activity, and while locked. Cancelling from the Live Activity, Disconnect and a force quit each kept
  the bytes, Retry continued, and the file matched the server's SHA-256.
- **Offline:** a saved PDF reopened at its page after a force quit. An update interrupted by Airplane
  Mode explained itself at its time limit, then three minutes, and left the saved bytes unchanged. The
  library worked in a narrow window and with VoiceOver.
- **Encrypted key:** a throwaway key signed in to a disposable `sshd`. Cancelling or swiping away the
  passphrase prompt opened nothing, and it was asked for again after Disconnect, backgrounding and
  locking.
- **Tab, with a wired keyboard:** focus stopped at the folder's search field. Tab has since been made
  to reach the library and the folder's rows ([iPad](IPAD.md#selecting-rows-with-the-arrow-keys)).
- **Profiling a 1,000-entry folder:** opening and Back each stalled the main thread for 80–100 ms, and
  scrolling to the end dropped runs of consecutive frames for 0.2–0.75 seconds at a time, a quarter to
  a third of the samples being in SwiftUI's List finding each new cell's row. That is
  [fixed](PERFORMANCE.md#scrolling-deep-in-a-large-folder-18-november).
- **Profiling the 191,002-byte report:** opening it stalled the main thread for 93 ms, with one 92 ms
  hitch. Scrolling dropped single frames about every 0.6 seconds, without runs.

## 18 November 2026 iPad evening checks

The same iPad, on a signed Release of `ad679dd`.

- **Saved-folder limits:** 20 nested levels, 257 folders, 10,001 files and 550 MiB were each refused
  with that limit's message. Nothing partial was published, and earlier copies were unchanged.
- **Links after another window changes the source:** once the saved folder had been updated or
  removed elsewhere, its open document's links asked for it to be reopened. Nothing reconnected.
- **Links between routes:** a copy saved through a second connection to the same Mac didn't satisfy a
  link in one saved through the first, until both came from the same connection.
- **Inactive HTML reader memory:** a page's WebKit content process took 43–50 MB, ended on the Home
  Screen, and ended about three seconds after another file was opened. The app itself grew from
  41–46 MB to 68–70 MB after being in the background; why was not established.

Traces, exported tables and logs of the iPad sessions are on the external SSD attached to the MacBook
Air, in `remotefiles-ipad-20261119/` and `remotefiles-followup-20261118/`.

## 21 November 2026 transfers on iPad

Uploads, copies between servers and several servers at once ([what they do](TRANSFERS.md)), on the
iPad Pro 11-inch (M5) and the iPhone 17 Pro (iOS 27.2.1), between 21 and 24 November. The server was
a throwaway OpenSSH daemon on the Mac, reached over Wi-Fi and Tailscale through a relay held to
16 Mbit/s that the Mac could cut. The copy journeys used a 96 MiB file of random bytes. The app was
a signed Debug build under its own bundle identifier, with a key authorised only on that daemon.

Each journey passed several times as the code changed; this is the last pass of each. The files were
identical to their sources, and no `.rf-upload-….part` file was left.

| Journey (`RealServerUITests`) | iPhone | iPad | Last passed |
| --- | --- | --- | --- |
| The relay cut for 25 seconds, then Retry continues | Passed | Passed | 24 Nov, `1b97d54` |
| 30 seconds on the Home Screen, no Retry needed | Passed | Passed | 24 Nov, `1b97d54` |
| Disconnect, then Retry continues | Passed | Passed | 24 Nov, `1b97d54` |
| Force quit, then Retry continues | Passed | Passed | 24 Nov, `1b97d54` |
| Two servers connected during a copy between them | Passed | Passed | 24 Nov, `1b97d54` |
| Files picker, 5 MiB | Passed | Passed | 24 Nov, `1b97d54` |
| Locked and left: finishes, and is listed as finished after a relaunch | Passed | Passed | 24 Nov, `1b97d54` |
| A file dragged from Files onto an empty folder | — | Passed | 24 Nov, `1b97d54` |
| Photo picker | Passed | Passed | 23 Nov, before the merge |
| A file dragged onto a row of a folder with files | — | Passed | 22 Nov, before the merge |

On simulators, a drag landed in the folder on screen and nowhere else after changing server, opening a
subfolder and going back. A simulator grants no background time and doesn't protect files while
locked, so a copy locked there stops, keeps its bytes and finishes on Retry.

The two-servers journey stalled once in nine runs on the iPad on 23 November. For over six minutes
XCTest never saw the app become idle at the second server's form, with nothing being transferred and
the connection open. Four repeats under the same conditions passed, and the cause was not found.

### 23 November: no banner for a transfer over in a moment

What iOS did with the continued processing task that lets a transfer outlive the app's time on
screen. [Transfers](TRANSFERS.md#connections-and-background-behavior) has the rule this led to.

- **The banner.** On the iPad, iOS showed the task as a banner 556 points wide and 66 high over the
  folder's title, its Transfers button and **Folder actions**. It was there at every look from 10 to
  40 seconds into a copy, and for three to four seconds even for a 300 KB file. One swipe up put it
  away for the rest of that copy, which went on. With copies queued, it returned for about seven
  seconds as the copy completed, and not for the next.
- **When it doesn't appear.** After the app was closed during a copy, as XCTest does between
  journeys, fourteen copies over two hours had none, until the iPad was restarted. Other developers
  report the same, and an Apple engineer says an app has no control over how the task is shown
  ([thread 804515](https://developer.apple.com/forums/thread/804515),
  [thread 805088](https://developer.apple.com/forums/thread/805088)). So a run without a banner shows
  nothing unless a larger copy beside it has one.
- **Asking only as the app leaves the screen** kept the banner away, and a copy still went on behind
  the Home Screen. Locked by the side button, every such copy stopped, in two builds, iOS refusing the
  request because "the required application is not in the foreground". The owner was offered that,
  a setting, and no task on an iPad, and kept the banner.
- **Transfers under 8 MiB** ask for no task as they start. Three 300 KB copies then had no banner at
  any of 45 looks, and three 300 KB downloads none at 33; the 100 MB transfers after them had theirs.
- **Short copies locked on as they started.** 7 MiB at 4 Mbit/s finished 16–17 seconds later on both
  devices. By hand at 0.3 Mbit/s, iOS's short background time ran out after 26.4 and 26.3 seconds on
  the iPad and, by the server's log, about 27 on the iPhone. The row said iOS had stopped it, and
  Retry finished it.
- **XCTest keeps the app awake.** Under a test session the short time never ran out, in copies of 62
  and 213 seconds. Check it by hand, with the app opened from the Home Screen.
- **A 100 MB download locked on by hand** (iPad, 24 November) had its last byte a minute and a half
  into the lock and read as completed after the unlock. Under XCTest, a download whose test ended
  during the lock was listed as interrupted ([why](DOWNLOADS.md#background-behavior)).

### Not checked on a device

- What the Lock Screen shows for a task that ends while the device is locked.
- A download of under 8 MiB locked on, or a lock made by closing a cover.
- The short time on the iPhone, timed on the phone itself.
- When the banner comes for a slow short transfer, now that it is looked at every two seconds.
- Transfers on a mobile network, or to a server other than that daemon. Other servers are covered
  without a device by the [compatibility suite](SERVER_COMPATIBILITY.md#uploads-on-other-servers-22-november-2026).
- VoiceOver on the transfer screens. The simulator lane reads them.
