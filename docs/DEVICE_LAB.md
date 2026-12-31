# Device lab

[← Documentation](README.md)

`scripts/device-lab.py` builds, installs and tests RemoteFiles on a paired iPhone or iPad, and runs the
server, network faults and checks that a person or a one-off script used to supply. Start every physical-device
session with it instead of writing new tooling; extend it when it lacks something.

```sh
scripts/device-lab.py doctor                       # what is ready, and what needs a person (HUMAN: lines)
scripts/device-lab.py server start                 # disposable SSH fixture + fault proxy on this Mac
scripts/device-lab.py build                        # snapshot of this worktree as the separate "RF Lab" app
scripts/device-lab.py install
scripts/device-lab.py test --suite channel         # cancellation, outages, one-channel server
scripts/device-lab.py test --suite transfers       # copy, cut, background, disconnect, force quit, Files upload
scripts/device-lab.py test --only RemoteFilesUITests/RemoteFilesUITests/testBrowseReadRefreshAndReturn \
  --look default --look dark --look large-text     # once per appearance; settings restored afterwards
scripts/device-lab.py server stop
```

It needs Xcode, a signed-in development team, the device paired with this Mac (wirelessly is fine) with
Developer Mode on, and Tailscale on both. It uses only the system Python and the standard library, so it runs
under `/usr/bin/python3`; project generation picks a Python 3.12 or later from `PATH`.

## What it does

| Command | Does |
| --- | --- |
| `doctor [--json] [--require-direct]` | Checks host load, disk (and APFS local snapshots when low), Xcode, signing identity and installed provisioning profiles covering the device and `dev.iris.RemoteFilesLab`, SSH session (signing fails over SSH), Python, `DevToolsSecurity`, Tailscale and the device's tailnet route (direct or relayed; `--require-direct` fails when relayed), Little Snitch, pairing, tunnel, lock state, Developer Mode, the installed lab build and the fixture. Ends with what only a person can do. |
| `wait` | Waits until the device is reachable and unlocked. `test` does this itself (`--wait`). |
| `server start/stop/status [--env]` | Three loopback `sshd`s (main, `MaxSessions 1`, fault control) behind a user-space proxy on the Mac's tailnet address. Files, keys and logs live in `~/Library/Developer/RemoteFilesDeviceLab/server`. The data daemons allow SFTP only (no shell, exec, TTY or forwarding), from an SFTP server that a sandbox profile confines to the fixture's files; keys carry `restrict`, and `stop` removes the keys the app generated. |
| `fault PORT ACTION` | `shape DELAYms JITTERms 0% RATEmbit\|none`, `blackhole`, `restore`, `clear`, `reset`, and `forget`: the connections open now go silent for good while new ones work, as when a phone leaves Wi-Fi. `server/logs/proxy.log` has the time of every connection, fault and ending. |
| `build` | Copies the worktree (respecting `.gitignore`) into a durable snapshot, adds `Tests/DeviceAcceptance`, regenerates the project, rewrites the bundle ID to `dev.iris.RemoteFilesLab` and the name to "RF Lab", stamps the build number, and builds for testing with `--jobs` (default `2`): Debug by default, or `--configuration Release`, built with testability so the hosted tests compile, for timing. |
| `install` | Installs that build and checks the device reports the stamped build number. |
| `test` | Runs suites from the last build, refusing one whose app or test sources differ from the worktree (`--allow-stale` to override) or a relayed Tailscale route when `--require-direct` is set. Applies looks, reacts to test output (below), collects crash reports, restores settings and writes `summary.json`. A selection passes only if every named test, and at least one test of every named class, passed: skips alone fail. |
| `app launch\|terminate\|suspend\|resume\|state` | Lab app lifecycle through `devicectl` (`--production` for the installed RemoteFiles, `--demo`). |
| `look`, `voiceover`, `rotate` | Appearance, Dynamic Type, Reduce Motion/Transparency, Increase Contrast, VoiceOver and orientation. The first change saves the device's settings; `look --restore` puts them back. |
| `screenshot`, `record` | Screen capture and recording into the evidence folder. `devicectl` does not offer screen recording for an iPhone 17 Pro on iOS 27.2; record from a UI test's attachments or Xcode instead. |
| `pull`, `push` | Copy into or out of the lab app's data container. |
| `crashes` | Copy RemoteFiles crash reports off the device. |
| `drive -- ARGS` | `agent-device` on the physical device, bound to the lab session. Needs `DevToolsSecurity` enabled on the Mac. Accessibility snapshots work over a wireless pairing; on 7 December 2026 (agent-device 0.21.41) every tap failed with "lost its transport response", so drive interactions with XCUITest journeys (`test --only`) and use `drive` to look. |

Evidence for each run goes to `~/Library/Logs/RemoteFilesDeviceLab/<time>-<command>/`: the xcodebuild log,
`.xcresult`, screenshots, crash reports and `summary.json` (device, build stamp and source, per-look results,
markers the tests printed, what the lab did). Nothing goes to `/private/tmp`, which a reboot clears.

### Direct routes and foreground queue measurements

For `--require-direct` or `--queue-guest`, set `REMOTEFILES_LAB_PEER_UDID` to the selected device's UDID and
`REMOTEFILES_LAB_PEER` to its unique iOS peer name, preferably the full MagicDNS name. Confirm that mapping
before the run. An ordinary `doctor` can infer a device type for diagnostics. A direct check requires the explicit
mapping. Guest runs require the same online, directly connected node ID before and after the test. These two
observations cannot exclude a temporary route change in between.

On an idle, reserved device, start with `scripts/device-lab.py --device "$UDID" doctor`. For the local component
on a dedicated simulator, substitute `--simulator "$UDID"` in the commands below and omit the physical check.

```sh
scripts/device-lab.py --device "$UDID" build --scheme RemoteFilesCoreCI --configuration Release --no-provisioning-updates
scripts/device-lab.py --device "$UDID" test --queue-screen download
scripts/device-lab.py --device "$UDID" test --queue-screen upload
```

Each test runs one direction in the separate lab test host. The lab requires a fresh build and one newly
generated plan. Before launch it checks the recorded SHA-256 of the plan and of both Release executables
(`RemoteFilesTestHost` and `RemoteFilesTests`). Rebuild once if the queue receipt lacks these hashes. A busy
lab lock or locked device stops the sample. The default `component` transport runs real managed queues and scrolling
lists with immediate local file operations. Its downloads use the serial fallback. For `sftp` on a physical device,
add `--queue-guest ROOT TAILNET_IP:PORT` only for an assigned, isolated `rfbench` fixture on this Mac. Its owner
stages the synthetic files, verifies the result and retires the output. See [the fixture contract](../Tests/DeviceAcceptance/QueueScreenTests.swift).

Compare only like versions, platforms and transports. In both versions `elapsedMS` runs from admission of
100 preselected 8 KiB files to observed queue idle, polled every 5 ms. Listing, file preparation and byte
verification are outside it. `firstVisibleMS` is the first callback observing multiple visible cells during
active work. `frames` counts main-run-loop callback intervals. `gapsOverTwiceIdle` counts those longer than
twice the idle median plus 1 ms, once per gap.

Unversioned samples (v1) ended when a 10 ms poll observed a callback after drain, potentially including extra
callbacks. Version 2 ends on the first such callback. For each display timestamp interval, divide by the preceding
effective period (`targetTimestamp - timestamp`), round to the nearest whole slot and count slots beyond the first
as `estimatedMissedRefreshes`. Exclude unusable pairs and period changes exceeding 5% of the shorter period.
`estimatedMissedRefreshShare` divides the estimate by the sum of estimated misses and eligible intervals
(`estimatedRefreshGaps`). These measurements describe scheduling and cannot establish rendered frame rate.
The lab rejects samples whose callback gap ranks and long-gap count contradict each other or cannot cover
the elapsed window. On hardware it also compares the reported OS with the refreshed device record when
available, treating trailing zero version components as equivalent.

## Suites

- **channel** — `DeviceChannelAcceptanceTests`: cancelling a download, a folder save and a content search;
  an idle deadline, resume and a short outage on the phone's own socket; a connection that goes silent while new
  ones work; a one-channel server. Faults come from
  the test through the control port. The fixture is macOS, so the app searches over SFTP; the Linux server
  helper's cancellation still needs the [Linux fixture](../Tests/DeviceAcceptance/README.md).
- **transfers** — the real-server journeys of 21 November ([record](REAL_SERVER_ACCEPTANCE.md#21-november-2026-transfers-on-ipad)).
  The lab makes a 96 MiB file and an empty `inbox`, shapes the link to 16 Mbit/s, puts a 5 MiB file in RF Lab's
  Documents for the Files picker, authorises the key the app generates when the test prints it, cuts the network
  for 25 seconds once the partial copy on the server reaches 25 MiB, changes a document while the app that has
  it open is in the background, and afterwards compares every copy in
  `inbox` with its source. It fails on a leftover `.rf-upload-` file, and unless every journey that passed left
  its file there: one intact `big.bin` per copy journey, the upload, and a photo for the optional photo journey
  (counted only, as its source is unknown). A journey chosen alone with `--only` runs after
  `testPreparePublicIdentity`, which the lab adds.
- **ui** — `RemoteFilesUITests`, the demo-mode journeys. Long on a device; prefer `--only`.

`--look NAME` (repeatable: `default`, `dark`, `large-text`, `reduce-motion`, `reduce-transparency`,
`contrast`) runs the selection once per appearance, each from the same neutral settings. The lab reads the
settings back from the device and stops if it did not take them; `summary.json` records them. `--env KEY=VALUE` adds runner settings.

### Auto-Lock

`test` keeps the screen awake while RF Lab, its hosted test app or the accessibility fixture is active.
It uses the app's idle timer and leaves the device's Auto-Lock setting alone. The app restores its previous
timer state when it loses focus and reapplies the override when it becomes active again. At teardown the lab
signals any surviving app to stop. If the Mac disconnects, the override expires after `--timeout-minutes`
from app launch, including time asleep. Normal launches, including `app launch`, keep their usual behaviour.
The lab reserves `REMOTEFILES_DEVICE_LAB` and `REMOTEFILES_LAB_TIMEOUT` and rejects them in `--env`.

Keep the device awake through startup. Auto-Lock can still take effect between launches, on the Home Screen
or in another app. For a test that deliberately waits there longer than the device's Auto-Lock interval,
extend the interval manually for that session and restore it afterwards.

### Test output the lab acts on

While a run holds the fixture, the lab reads the tests' output as it streams: a `REMOTEFILES_PUBLIC_KEY=` line
authorises that key on the fixture, the network-cut journey's start arms the cut described above, and
`REMOTEFILES_LIFECYCLE_BACKGROUND_READY` changes the document that journey has open. Add a new
reaction to `Hooks` in `scripts/device-lab.py` rather than writing a watcher; a test must still wait for its
effect (for example by polling the server), because the lab acts after the line arrives.

## Sharing the Mac and the device

Locks in `~/Library/Developer/RemoteFilesDeviceLab/locks` name their holder. A build is exclusive of installs
and tests reading its products, and removes the previous build's manifest before it changes them, so nothing
installs half-built products. The builder fingerprints inputs after acquiring the lock, verifies the snapshot
against the checkout before generation and takes the acceptance tests from that snapshot.
One run at a time uses a device, and one uses the fixture's faults and files.
The lab only installs its own app; it has no way to build or install over the owner's RemoteFiles.

The fixture's daemons listen on loopback and are reached through the proxy on the tailnet address, so a peer
needs one of the fixture's keys: the test client key, which the channel suite hands to the device's test
runner, or a key the lab app generated. What a key reaches is the fixture's files alone. The SFTP server runs
under `sandbox-exec` with a profile that denies reading file contents and writing anywhere but those files
(the server binary and system libraries excepted), because without root there is no chroot or separate
account; sshd itself cannot run inside the sandbox. File names and sizes elsewhere can still be looked up one
known path at a time, but not listed or read. A client can make links inside the fixture, so the lab's own
writes, deletions and reads there go through folder descriptors that never follow one. `server stop` also ends
SFTP sessions still open, which sshd would otherwise keep serving. The fixture's processes start with a minimal
environment, without the agent's session variables or tokens. Stop the fixture when the session ends.

On 7 December 2026 the fixture's processes were killed outright several times while idle, by something on the
shared Mac that was not identified (it left the lab's own idle test processes alone). Suites that need the
fixture therefore start it again when it has gone, and say so; app keys go with it and are authorised again.
`doctor` says which of its processes went. The proxy logs a SIGTERM or SIGHUP before it exits, so a proxy log
without that line means the process was killed outright.

## What still needs a person

`doctor` prints these as `HUMAN:` lines. Most are once per device or Mac:

- Pairing a device with this Mac (a cable and Trust, then "Connect via network"), Developer Mode, and signing in
  to Tailscale on it.
- Unlocking the device before testing. The lab waits for an unlocked device and warns if it locks mid-run
  (see [Auto-Lock](#auto-lock)).
- `sudo DevToolsSecurity -enable` once on the Mac, for `drive` only.
- The passcode for "Enable UI Automation" before UI tests. iOS asks on a new bundle ID and again later: on
  7 December 2026 it asked a second time about an hour and a half after the first, with the same lab app. The lab
  prints a `HUMAN:` line and retries once, and iOS gives up after a minute. Unit and channel suites don't ask.
  The lab app keeps one bundle ID and is never uninstalled, so its Local Network grant is needed only once.
- Real Airplane Mode, cellular-only routes and Wi-Fi changes (iOS gives no API); packet loss and kernel-level
  shaping (`Tests/NetworkFaultAcceptance` on a Linux host with root); Face ID; locking a device with a passcode
  and unlocking it again; anything judged by eye or feel.

## Manual acceptance, automated

How the [manual checklist](MANUAL_ACCEPTANCE.md) stands with the lab. "Lab" means a suite or command does it
without a person; "building blocks" means the lab has the pieces but no journey uses them yet.

| Step | Status |
| --- | --- |
| 2 Cellular over Tailscale | Person: iOS cannot turn Wi-Fi off. The lab shows whether the route is direct or relayed. |
| 3 Refresh after a server change; interrupted refresh | Lab, on return from the background: `--suite transfers`. Building blocks for the rest: the fixture's files on this Mac and `fault`. |
| 4 Background/foreground teardown; encrypted key prompts; lock | Teardown and the fresh read on return: `--suite transfers`; also `app suspend/resume/terminate`. Prompts are UI journeys. Lock with a passcode: person. |
| 5 Local Network denial and recovery | Person once: the tailnet fixture avoids the prompt; denying it changes the device's settings. |
| 6 Appearance, Dynamic Type, Reduce Motion/Transparency | Lab: `--look`. VoiceOver on/off is automated (`voiceover`); judging what it reads is not. |
| 7 Profiling on the device | Person or a separate `xctrace` run; the lab does not profile. |
| 8, 13 Content and PDF search | UI journeys exist in demo mode; against the fixture: building blocks. |
| 9–11 Offline copies, folders and links | Demo-mode UI journeys; lab `app terminate` covers relaunch. |
| 12 Rotation in long documents | `rotate` (iPhone); iPad window resizing: person. |
| 14–15 Uploads and interrupted transfers | Lab: `--suite transfers` (cut, background, disconnect, force quit, Files picker, server-side comparison). Airplane Mode and locking: person. Photos: simulator only. |
| 16 Two servers on iPad | Lab: in `--suite transfers`; needs the iPad paired. |
