# Build and test

[Documentation](README.md) · [RemoteFiles](../README.md)

This guide is for building and changing the app. Run commands from the repository
root with Xcode 27.0 or newer and an available iOS 27 simulator; substitute your
simulator name in the examples. For a first look at the app, run the Demo workspace
in step 3 below. To validate a change, choose a test command based on the behavior
you changed and use [automated acceptance](AUTOMATED_ACCEPTANCE.md) when you need
the full integration evidence.

## Build and run

1. Open `RemoteFiles.xcodeproj` in Xcode 27.0 or newer.
2. Select the shared **RemoteFiles** scheme and an iOS 27 simulator. Dependencies resolve from the checked-in lockfile.
3. Run. The app starts with an empty real library. **Settings → Explore Demo** is an explicit sample workspace; it is never used as a connection-error fallback. The `--demo` launch argument also selects that mode.
4. The project uses the Iris Giertuga development team for this workspace. For another developer, select your own signing team under Signing & Capabilities and set an available bundle ID if necessary. Keep the paired iPhone unlocked with Developer Mode enabled when installing or running tests.

```sh
xcodebuild -project RemoteFiles.xcodeproj -scheme RemoteFiles \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build
xcodebuild -project RemoteFiles.xcodeproj -scheme RemoteFiles \
  -destination 'generic/platform=iOS' -derivedDataPath DerivedData-device \
  CODE_SIGNING_ALLOWED=NO build
```

Simulator signing is ad hoc and requires no personal development team. The generic device command checks compilation; it does not produce an installable signed iPhone build.

After adding test files, run `python3 -B scripts/generate-project.py` to include them in the hosted Xcode targets.

## Revyl cloud simulator

From the repository root on a Mac with Xcode 27+, run:

```sh
scripts/revyl.py
```

Install the [Revyl CLI](https://docs.revyl.com/install) first if needed
(`uv tool install revyl`, tested with v0.2.213). On first use, follow the
CLI sign-in link and approve the matching code for the organization that owns
the RemoteFiles project. If sign-in times out, check `revyl ping` and access to
`backend.revyl.ai` over HTTPS. Uploads also use a separate S3 connection.

The [launcher](../scripts/revyl.py) checks for a Free account with pay-as-you-go
off and iOS minutes remaining, then builds the [preview profile](../.revyl/config.yaml)
locally. It uploads the simulator bundle to the linked **RemoteFiles** iOS app,
checks the balance again and opens that exact build on an iPhone 18 Pro in
Demo mode. Try **Projects → Reports**. Revyl retains
session video and device logs, so keep real server details and keys out of the session.

**Stop the session when finished** using the stop command printed by Revyl.
Closing the viewer can leave it running. The five-minute timeout applies to
inactivity only. Use `revyl device list` to find the session ID if needed.

```sh
revyl device stop --session-id <session-id> --wait
revyl billing status                         # current shared allowance
scripts/revyl.py --build-only                # no sign-in, upload or session
scripts/revyl.py --no-open                   # print the live link for another browser
revyl device targets --platform ios          # choose a model with iOS 27 or later
scripts/revyl.py --model "iPhone Duo"
```

Each launch requests one simulator. The linked project has automatic PR
reviews disabled. The launcher uses no cloud build or CI trigger. A bare
`revyl build` defaults to uploading source for a remote build and bypasses
the launcher's allowance checks. For the local regression
tests, run `python3 -B scripts/test_revyl.py`.

## Reproducible verification

The package tests are a useful starting point. Use the OpenSSH launcher when a
change touches transport or its fixture, and the signed Simulator host for iOS
and Keychain behavior. The commands below do not establish physical-device
acceptance.

```sh
swift test                         # unit tests; real-server cases explicitly skip without a fixture
scripts/test-openssh.sh swift test  # isolated real OpenSSH fixture, generated temporary keys
scripts/test-openssh.sh xcodebuild -project RemoteFiles.xcodeproj \
  -scheme RemoteFiles -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath DerivedData -collect-test-diagnostics never \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test
python3 -B scripts/test_runner_finalization.py -v  # runner failure/cleanup regressions
python3 -B Fixtures/generate-fixtures.py /private/tmp/remotefiles-fixtures
# Optional actual iOS VoiceOver speech/focus checks (Xcode 27, local fixtures):
scripts/test-voiceover.sh SIMULATOR_UDID /private/tmp/remotefiles-voiceover-run
```

The optional VoiceOver runner builds the generated `RemoteFilesAccessibility` scheme, whose app puts a local fixture entry point around the production packages. It tests the current production reader/image views, records actual `XCUIVoiceOverService` utterances and screenshots, and restores the original Simulator VoiceOver enabled state after each test. Use a fresh output directory. It does not install on a physical phone or open external links. Simulator speech/focus checks do not establish touch gestures, rotor behaviour, Braille, or physical-device acceptance.

Use the signed simulator test command for the actual Keychain tests: an unsigned simulator test host returns Keychain error `-34018`. The fixture launcher forwards its environment into iOS XCTest through `TEST_RUNNER_REMOTEFILES_*`; do not run the integration test command without the launcher and count skipped server tests as passed. `-collect-test-diagnostics never` avoids diagnostic collection unrelated to this bounded test run.

The OpenSSH fixture binds loopback port 22222 (override `REMOTEFILES_TEST_PORT`) and starts a separate bastion on the next port (override `REMOTEFILES_TEST_JUMP_PORT`). Reserve both ports. Each server authorises only its own generated test keys in a temporary file, uses its own host keys/config, disables passwords/PAM, and cleans up on exit. It does not edit the Mac’s SSH configuration or existing keys. It runs under the current account, so tests intentionally touch only its generated fixture directory. Starting this fixture requires permission to run local loopback networking in restricted environments.

### Matched OpenSSH suite

The fixture above uses the system's OpenSSH. Tests of the disabled [composite identity prototype](KEY_SUPPORT.md#composite-post-quantum-identity-prototype) need one exact release for every OpenSSH program, so they have their own opt-in mode:

```sh
scripts/build-openssh-suite.sh 10.6p2   # once: builds into .build/openssh-suite/10.6p2, installs nothing system-wide
REMOTEFILES_OPENSSH_SUITE=10.6p2 scripts/test-openssh.sh \
  swift test --disable-sandbox --filter CompositeIdentityOpenSSHTests
```

- **The build** downloads the release tarball, or takes `REMOTEFILES_OPENSSH_TARBALL`, and refuses one whose SHA-256 is not the pinned value. It links Homebrew's `openssl@3` and writes what it built to `PROVENANCE` beside the programs.
- **The run** starts `ssh-keygen`, `sshd` and `sftp-server` from that build only, and stops with exit status 2 if any is missing or reports another version; it never falls back to the system's. It then re-runs itself, and so the given command, under `sandbox-exec` with no network beyond loopback and no name lookups, checks that egress is refused, gives OpenSSH an empty home, unsets the agent variables and takes two free private ports. SwiftPM cannot start its own sandbox inside that one, hence `--disable-sandbox`.
- **Keys** are generated for the run and deleted with it, composite ones included. Tests pin the host keys from `host-pinned.pub` and `jump-host-pinned.pub`, which are derived from the private halves rather than taken from a listener.
- **The release before**, OpenSSH 10.5p1, is optional and pinned the same way: build it with `scripts/build-openssh-suite.sh 10.5p1` and add `REMOTEFILES_OPENSSH_PREVIOUS=10.5p1`. One test starts its `sshd` with that release's defaults, which know only the experimental key type, and another imports keys its `ssh-keygen` made. The fixture's own servers stay on 10.6p2, and without the setting those two tests skip.
- **`REMOTEFILES_TEST_USER_AUTH`** sets what the launcher's own destination listener accepts: `conventional` (the default, the usual allowlist), `upstream-defaults` (no `PubkeyAcceptedAlgorithms` line) or `composite-only`. The bastion always keeps the conventional allowlist and its own Ed25519 key. Most tests start their own servers with the policy they name, so one run covers all three; the setting matters to `testTheLaunchersOwnListenerFollowsItsRecordedPolicy`.
- **Evidence:** the versions, `sshd -T` policy for the fixture's user and the bound ports are printed with an `[openssh-suite]` prefix and copied to `REMOTEFILES_OPENSSH_EVIDENCE` if set; `REMOTEFILES_SSHD_LOG` keeps the server logs as before. Tests print one `[composite-evidence]` line each, with fingerprints shortened.

Those tests live in `Tests/OpenSSHSuiteAcceptance`, which `Package.swift` compiles only when `REMOTEFILES_OPENSSH_SUITE` is set. An ordinary run and CI don't include them, so a green CI run says nothing about them. Tests that start their own `sshd`, `ssh-keygen` or `sftp-server` take the suite's when it is set and the system's otherwise.

### Latency benchmark

Loopback has almost no latency, so it hides round-trip costs. `scripts/benchmark-latency.sh` starts the same isolated fixture and puts `scripts/latency_proxy.py`, a loopback TCP proxy that delays each direction by half the RTT, in front of it. It then times cold connect, listings, a symlink lookup, small and large reads, an unchanged reopen, a 3 MiB download, and [saving an edit, renaming, moving and deleting](FILE_MANAGEMENT.md#how-fast). Arguments are RTT in milliseconds (default 40), per-direction Mbit/s (default 0, unlimited) and runs (default 5); each `BENCH` line reports the median and fastest run.

```sh
scripts/benchmark-latency.sh 40        # Tailscale or good Wi-Fi
scripts/benchmark-latency.sh 150 20    # cellular-like: 150 ms RTT, 20 Mbit/s
```

The proxy models fixed delay only, with no loss, jitter or reordering, and it changes no system network settings. Use it to compare revisions on the same Mac, not to predict field timings.

For optimized builds, more scenarios, memory and physical-device runs, use `scripts/benchmark_performance.py`; see [Performance](PERFORMANCE.md).

See [PREVIEW_STATUS.md](../PREVIEW_STATUS.md) for **actual** results and outstanding acceptance, [SSH_SPIKE.md](SSH_SPIKE.md) for the dependency decision, [RENDERER_SPIKE.md](RENDERER_SPIKE.md) for rendering evidence, and [ROADMAP.md](../ROADMAP.md) for deferred scope. Citadel is vendored from an exact upstream commit with cancellation, authentication, SFTP and output-bound fixes; its original license is retained. See [its provenance](../Vendor/Citadel/UPSTREAM.md) and the [local maintenance and optional release migration](CITADEL_UPSTREAM.md) before replacing it with a published package.

## Full acceptance

For repeatable verification of the current source, use
[scripts/test-acceptance.py](../scripts/test-acceptance.py) with an available iOS 27
Simulator and a fresh evidence directory. It records the exact source snapshot,
requires all macOS/OpenSSH, signed hosted/demo UI, actual VoiceOver and Release
compile lanes, and reports missing tests or unexpected skips as failures.
[Automated acceptance](AUTOMATED_ACCEPTANCE.md) distinguishes these results
from the physical-device and human checks that remain.

## GitHub Actions CI

[Preview the lanes for a change](CI.md#selection-rules) or [investigate a failed run](CI.md#investigating-a-failure).

## Renderer performance

Textual is locally vendored at the original pinned revision with focused startup and reader accessibility fixes. [Provenance](../Vendor/Textual/UPSTREAM.md) records the changes and license; [performance evidence](READER_PERFORMANCE.md) records simulator and physical-iPhone measurements, tests, and remaining limits.
