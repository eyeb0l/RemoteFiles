# M5 iPad Pro Secure Enclave acceptance

Use an unlocked M5 iPad Pro with a passcode and Face ID enrolled, a Mac with Xcode 27 or newer,
and a disposable OpenSSH fixture on a private network reachable from the iPad. Record the iPad model,
iPadOS build, source commit and test time. The 1 December 2026 results cover the Mac mini and iPhone
17 Pro. This procedure records a separate iPad result. [Previous results](KEY_SUPPORT.md#secure-enclave-keys)

RemoteFiles shares saved profiles, public-key metadata, host trust and confirmed keys between windows
([details](KEY_SUPPORT.md#secret-lifecycle)). A confirmation in one window serves the others.
Losing focus alone does not clear it. Disconnecting a server or backgrounding a window clears it unless
another connection in a foreground window still uses the key; backgrounding the last window always does.
The transport asks for confirmation before opening the SSH socket.

## Build the isolated app and test host

Run from the repository root. The snapshot includes the opt-in test file from the working tree. The
three lab bundle IDs give the app, test host and test bundle separate identities from normal installs.
Use a connected, paired development iPad with Developer Mode enabled and development signing for those
IDs. `signing_flags=()` uses existing profiles. If you choose to have Xcode provision the lab IDs on
your development team, use `signing_flags=(-allowProvisioningUpdates)`.

```sh
ipad_udid='IPAD_UDID_FROM_XCODE'
signing_flags=()
run=$(mktemp -d /private/tmp/remotefiles-ipad-enclave.XXXXXX)
printf 'Evidence directory %s\n' "$run"
mkdir "$run/source"
git rev-parse HEAD > "$run/source-commit.txt"
git archive HEAD | tar -x -C "$run/source"
cp Tests/SecureEnclaveAcceptance/SecureEnclaveAcceptanceTests.swift "$run/source/Tests/RemoteFilesCoreTests/"
shasum -a 256 "$run/source/Tests/RemoteFilesCoreTests/SecureEnclaveAcceptanceTests.swift" > "$run/test-source.sha256"
cd "$run/source"
python3 -B scripts/generate-project.py
python3 -B - <<'PY'
from pathlib import Path

project = Path("RemoteFiles.xcodeproj/project.pbxproj")
contents = project.read_text()
for target in ("RemoteFiles", "RemoteFilesTestHost", "RemoteFilesTests"):
    setting = f"PRODUCT_BUNDLE_IDENTIFIER = dev.iris.{target};"
    assert contents.count(setting) == 2, setting
    contents = contents.replace(setting, f"PRODUCT_BUNDLE_IDENTIFIER = dev.iris.{target}EnclaveLab;")
project.write_text(contents)
PY
```

### Hosted hardware test

Keep the iPad unlocked while Xcode runs the test. The test generates a P-256 key with confirmation
disabled, reopens its handle using a fresh store backed by an isolated Keychain service, signs and
verifies a challenge, checks `.notExportable`, deletes the key and checks that a fresh store sees
`.missingSecret`. It does not need a network fixture. It checks reopening the Keychain record with a
new store in the same process. The app relaunch is covered below.

```sh
set -o pipefail
xcodebuild test -project RemoteFiles.xcodeproj -scheme RemoteFilesCoreCI -configuration Debug \
  -destination "id=$ipad_udid" -derivedDataPath "$run/DD" -onlyUsePackageVersionsFromResolvedFile \
  "${signing_flags[@]}" -parallel-testing-enabled NO -resultBundlePath "$run/ipad-hardware.xcresult" \
  -only-testing:RemoteFilesTests/SecureEnclaveAcceptanceTests/testKeychainHandleReopensOnDeviceAndRefusesExport \
  2>&1 | tee "$run/ipad-hardware.log"
xcrun xcresulttool get test-results summary --path "$run/ipad-hardware.xcresult"
```

Count this as passed only if the result shows one passing test on the identified physical iPad. The
software stand-in tests and the Mac's loopback OpenSSH test have their own results. Neither measures
what the iPad does when an actual scene enters the background or when Face ID asks for confirmation.

### App for the physical journey

```sh
xcodebuild build -project RemoteFiles.xcodeproj -scheme RemoteFiles -configuration Debug \
  -destination "id=$ipad_udid" -derivedDataPath "$run/DD" -onlyUsePackageVersionsFromResolvedFile \
  "${signing_flags[@]}" 'INFOPLIST_KEY_CFBundleDisplayName=RemoteFiles Enclave Lab' \
  2>&1 | tee "$run/ipad-app-build.log"
app="$run/DD/Build/Products/Debug-iphoneos/RemoteFiles.app"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")" = dev.iris.RemoteFilesEnclaveLab && \
  xcrun devicectl device install app --device "$ipad_udid" "$app"
```

## Start the disposable SFTP fixture

Run on a Mac with a local Docker engine and an IPv4 address the iPad can reach on a private test
network. The commands use the repository's [chrooted OpenSSH fixture image](../Tests/ServerCompatibilityAcceptance/docker/openssh82).
The only mount contains synthetic files and a generated host key. SFTP is read-only, the account has
no shell, and each authorised key is restricted. Choose a free high port on that address. Leave the
app's **Require Post-Quantum Key Exchange** setting off for this fixture's OpenSSH 8.2.

```sh
local_docker_context='LOCAL_DOCKER_CONTEXT'
fixture_address='PRIVATE_MAC_IPV4'
fixture_port=22479
fixture_name="rf-ipad-enclave-${run##*.}"
fixture_image="rf-ipad-enclave:lab-${run##*.}"
fixture_dir="$run/fixture"
fixture_docker() {
  local endpoint
  endpoint=$(docker context inspect "$local_docker_context" --format '{{.Endpoints.docker.Host}}') || return
  case "$endpoint" in
    unix://*) docker --context "$local_docker_context" "$@" ;;
    *) printf 'Choose a local Docker context with a Unix socket.\n' >&2; return 1 ;;
  esac
}

mkdir -p "$fixture_dir/files"
chmod 755 "$fixture_dir/files"
printf 'RemoteFiles iPad acceptance %s\n' "$fixture_name" > "$fixture_dir/files/probe.txt"
chmod 644 "$fixture_dir/files/probe.txt"
printf 'Synthetic fixture file\n' > "$fixture_dir/outside.txt"
ssh-keygen -q -t ed25519 -N '' -f "$fixture_dir/host"
ssh-keygen -lf "$fixture_dir/host.pub"
: > "$fixture_dir/client.pub"
fixture_docker build -t "$fixture_image" Tests/ServerCompatibilityAcceptance/docker/openssh82
fixture_docker run --rm -d --name "$fixture_name" -p "$fixture_address:$fixture_port:2222" \
  --mount "type=bind,src=$fixture_dir,dst=/fixture,readonly" "$fixture_image"
fixture_docker logs "$fixture_name"
```

In the lab app, generate two keys via **Settings → SSH Keys → Generate Key → Secure Enclave**.
Name them **Confirmed** (leave **Ask for Face ID Before Use** on) and **Quiet** (turn it off).
Generation should show no key-use prompt. Transfer only the OpenSSH **public** lines and save one
per file as `$run/Confirmed.pub` and `$run/Quiet.pub`. Record both fingerprints. The function below
replaces the lab account's authorisations in the running container. It keeps the same host key and
never invokes RemoteFiles' **Install Public Key on Server** action.

```sh
set_fixture_keys() {
  local keys file
  for file in "$@"; do ssh-keygen -lf "$file" || return; done
  keys=$(awk 'NF {
      if ($1 != "ecdsa-sha2-nistp256" || NF < 2) { invalid = 1; next }
      print "restrict " $1 " " $2; count++
    } END { if (invalid || count == 0 || count != ARGC - 1) exit 1 }' "$@") || return
  fixture_docker exec -i "$fixture_name" sh -ec '
    next=$(mktemp /etc/remotefiles/authorized_keys.XXXXXX)
    trap '\''rm -f "$next"'\'' 0
    cat > "$next"
    chmod 644 "$next"
    mv "$next" /etc/remotefiles/authorized_keys
  ' <<EOF
$keys
EOF
}
set_fixture_keys "$run/Confirmed.pub" "$run/Quiet.pub"
```

Create and save three profiles for the fixture address and port, username `fixture`, starting folder
`/files`, with no jump host. Choose **Confirmed** for **Enclave 1** and **Enclave 2**, and **Quiet**
for **Enclave Quiet**. The first two are distinct saved connections, so each can open a fresh SSH
session while sharing a key within a window. Open **Enclave Quiet** first and allow Local Network if
iPadOS asks. Compare the host-key prompt with `ssh-keygen -lf "$fixture_dir/host.pub"` and accept the
matching fingerprint. Confirm the Quiet fingerprint and `probe.txt`, then disconnect it. Keep the
SSH log in view on the Mac during the physical checks.

```sh
fixture_docker logs --timestamps -f "$fixture_name" 2>&1 | tee "$run/ipad-sshd.log"
```

## Physical checks

Before the first protected sign-in, enable **Settings → Multitasking & Gestures → Windowed Apps** or
Stage Manager. Open a second lab window from the icon's **New Window** action. Arrange A and B side by
side, with both windows at the library. Do this before the prompt count starts, since going to Settings
or the Home Screen to arrange windows can end a foreground session. [Apple's window controls](https://support.apple.com/en-ie/125309)

Perform the rows in order. For each new connection match an `Accepted publickey for fixture` line
ending in the expected `ECDSA SHA256:…` fingerprint. Record the UTC time and remote port for that
connection and match closure back to it when checking backgrounding. Open `probe.txt` to verify the
fixture content. A rendered listing alone can come from cache. Record one row at a time to attribute
the SSH log and count only key-use prompts. Record any separate iPadOS permission or lock-screen
prompt alongside the step.

| Check | Physical action | Expected evidence |
| --- | --- | --- |
| First use and reuse | In window A open **Enclave 1**, confirm with Face ID and open `probe.txt`. Refresh or reopen the file, then open **Enclave 2** while A stays foreground and the first connection remains open. | One key-use prompt before the first socket opens, no additional prompt when signing or using the second profile. `sshd` accepts the same Confirmed fingerprint on two distinct connections. |
| Two windows | In B, open **Enclave 1**, then alternate focus and use both visible windows. | B sees the same profiles, key and host trust. Its first use needs no prompt, because A's confirmation still stands, and earns its own SSH acceptance. A needs no new confirmation merely on losing focus. |
| Disconnect one window | In A, use **Disconnect All** from the connection row's context menu (or **Disconnect** if only one server is connected). In B, open **Enclave 2** for the first time. Then reopen **Enclave 1** in A. | A's connections close. Neither B's fresh handshake with Confirmed nor A's next use asks, because B's **Enclave 1** still uses the key. |
| Background A only | Minimise A with the system window controls while B stays visible. In B, disconnect only **Enclave 2** with **Enclave 1** still connected, then reopen **Enclave 2**. Restore A and let its visible route reconnect, or reopen it if needed. | A's SSH connection closes while B's Enclave 1 remains open. Neither B's fresh Enclave 2 handshake nor A's reconnection after restoring needs a prompt, because B's Enclave 1 still uses the key. If the window arrangement sent both scenes to the background, record this row as inconclusive and repeat with B visibly foreground. |
| Whole-app background and device lock | In B, disconnect its Confirmed sessions and open **Enclave Quiet**. Leave A on **Enclave 1**. Go to the Home Screen or another app so neither lab window is visible. After observing closure, return and visit each window. Lock and unlock the iPad, then visit each window again. | Old browsing connections close, with no new authentication while both scenes are backgrounded. A asks once on the next use after each transition; B reconnects with Quiet without a key-use prompt once the iPad is unlocked. Allow the visible route to retry before manually reopening it. |
| Cancel and recover | Disconnect A fully. Before opening **Enclave 1**, keep your face away from the TrueDepth camera so Face ID cannot complete automatically. Cancel the key-use prompt. After the app reports that confirmation was declined, retry and approve. If iPadOS offers device-passcode fallback, repeat after disconnect using it. | Cancellation yields no socket or accepted public key and leaves the refusal visible until you retry. **Try Again** opens a fresh prompt, then the Confirmed fingerprint is accepted and the file opens. Record passcode fallback separately if tried. |
| Background during confirmation | With B idle at the library, fully disconnect A and start a fresh Confirmed connection with your face away from the camera. Go Home while the confirmation is outstanding. Return and allow a fresh prompt or explicitly retry. | The pending attempt never authenticates. The resumed attempt needs fresh confirmation and succeeds only after you approve it. If iPadOS prevents leaving while the prompt is outstanding, record this case as untested. |
| Export and relaunch | In the details screen for Confirmed and Quiet, check the algorithm, protection text and public-key copy. Confirm **Export Private Key** is absent from each view. Force-quit the lab app from the app switcher, relaunch it and reconnect with Confirmed. | The copied lines carry the same public fingerprints. The private export action is absent. The relaunched app asks once and `sshd` accepts the original Confirmed fingerprint again. XCTest supplies the separate API-level export refusal. |
| Replace a revoked key | Fully disconnect both windows, then run `set_fixture_keys "$run/Quiet.pub"` on the Mac. Try **Enclave 1**, confirm the prompt and observe the rejection. Generate a new Confirmed-style key named **Replacement**, save its public line to `$run/Replacement.pub` and run `set_fixture_keys "$run/Quiet.pub" "$run/Replacement.pub"`. Edit **Enclave 1** to use Replacement and reconnect. | The revoked fingerprint receives no new acceptance and the app reports authentication failure. The replacement prompts, has a distinct fingerprint, signs in and opens the same fixture file without changing host trust. This exercises the replacement procedure for a lost key without erasing a device. |

Record Pass, Fail, Blocked or Untested for every row. Include the prompt count per window, the first
unexpected observation, the device build, the hosted `.xcresult` and corresponding `sshd` lines.
Mark ambiguous evidence as inconclusive. Save public fingerprints and redact unrelated information
from screenshots or logs. Leave the iPad's enrolled biometrics and passcode in place.

## Clean up

Before removing the lab app, disconnect the windows, remove the three fixture profiles and delete
the generated keys in **SSH Keys**. This removes their Keychain records. Remove the lab app and
`dev.iris.RemoteFilesTestHostEnclaveLab` from the iPad. Stop the fixture after saving its log.

```sh
fixture_docker logs --timestamps "$fixture_name" > "$run/ipad-sshd-final.log" 2>&1
fixture_docker stop "$fixture_name"
fixture_docker image rm "$fixture_image"
rm -f "$fixture_dir/host"
```

## 2 December 2026 hardware result

This run and the next predate the shared key store, so each window asked for itself.

The signed lab app used source revision `965072d8` on an iPad Pro 11-inch (M5), iPadOS 27.2.1
(`24B156`). The hosted Secure Enclave test passed, with one passed test and zero failures or skips.
This run used a dedicated macOS OpenSSH 10.5p1 listener with read-only SFTP and a file sandbox.
The fixture preflight read the probe, blocked writes inside the test folder and blocked reads outside it.

Successful sign-ins asked for Face ID on first use of Confirmed in each window's foreground session.
Quiet reconnected without a prompt. OpenSSH logged fresh handshakes that confirmed window isolation after
Disconnect and after minimising one window. Both windows' old connections closed when both were
backgrounded or the device was locked. A connection with confirmation pending did not reach the
fixture while the app was backgrounded. Returning triggered a fresh prompt and a successful sign-in.
Both key details screens offered public-key copy and omitted private-key export. The original key
signed in again after the lab process exited and relaunched. The fixture rejected the revoked key
and accepted a replacement without asking the operator to re-accept the host key.

Cancelling Face ID required several dismissals before the app displayed the refusal. The fixture
received no connection during those prompts. Tapping **Try Again** produced one prompt and a
successful sign-in. Device-passcode fallback was not exercised.

## 3 December 2026 cancellation retest

A local probe reproduced automatic folder retries when Face ID reported a decline before the scene
became active. The fix preserves automatic retries for network failures on the visible connection
and refreshes on genuine foreground returns. Requests sharing one key confirmation also receive
the same decline. Three hosted regression tests passed on the M5 iPad Pro.

On lab build 2, cancelling once left the refusal visible. Face ID did not prompt again and the
fixture received no connection before **Try Again**. The explicit retry presented one prompt and
opened the test file. OpenSSH confirmed that it accepted the Replacement key's fingerprint.
