# SSH identity and server-key support

RemoteFiles generates dedicated Ed25519 keys with Swift Crypto, or ECDSA P-256 keys in the [Secure Enclave](#secure-enclave-keys), and imports single-key OpenSSH Ed25519, RSA and ECDSA private files. Private-key decryption uses Citadel; the app's small container-header reader only identifies formats and rejects unsupported configurations before decryption. File extensions are not used to identify keys.

The implementation extends [Citadel's pinned OpenSSH parser](https://github.com/orlandos-nl/Citadel/blob/ae8562f895de06ccb86fdb1cbb65fd99c8976e12/Sources/Citadel/OpenSSHKey.swift). Encrypted keys are read with 1 to 32 bcrypt rounds, which takes in what `ssh-keygen` writes by default (32 in OpenSSH 10.6, fewer in earlier releases). The upper bound is the app's limit on the work an imported file can ask for, not a recommendation for choosing protection on existing keys.

| Identity format | Preview behaviour |
| --- | --- |
| Generated Ed25519 | Supported; private seed stored only in Keychain |
| Generated Secure Enclave ECDSA P-256 | Supported where the device has a Secure Enclave (not the Simulator); the private key never leaves it, and Keychain holds only its device-bound handle |
| OpenSSH Ed25519, RSA 2048–8192 bits, ECDSA P-256/P-384/P-521, unencrypted (`none`) | Supported; original private representation stored only in Keychain |
| Any supported OpenSSH key above, AES-256-CTR + bcrypt 1–32 rounds | Supported, including a key encrypted by `ssh-keygen` with its default rounds |
| Any supported OpenSSH key above, AES-128-CTR + bcrypt 1–32 rounds | Supported |
| bcrypt rounds 0, or 33 or greater | Rejected with an unsupported-configuration message before any key is derived (re-encrypt a copy with `ssh-keygen -p -a 32 -f <key>` if needed) |
| AES-CBC, other encryption/KDF formats | Rejected |
| RSA below 2048 or above 8192 bits, DSA, security-key identities, PEM/PKCS#8, multiple keys | Rejected |
| OpenSSH `ssh-mldsa44-ed25519` (ML-DSA-44 + Ed25519, OpenSSH 10.6) | Rejected with a message that these keys aren't supported in this build. A [prototype](#composite-post-quantum-identity-prototype) exists behind a switch only tests can reach |
| OpenSSH `ssh-mldsa44-ed25519@openssh.com` (OpenSSH 10.4 and 10.5) | Rejected with a message to generate the key again with OpenSSH 10.6 or later; never relabelled |
| Public key only | Explicitly identified; cannot authenticate without its private identity |

RSA authentication uses [RFC 8332](https://www.rfc-editor.org/rfc/rfc8332) `rsa-sha2-512`, then `rsa-sha2-256` if the first offer is rejected; SHA-1 `ssh-rsa` signatures are never offered. Its public key still starts with `ssh-rsa`, so existing authorized keys and fingerprints stay valid. The exact pinned NIOSSH source is vendored with a narrow authentication-algorithm patch; see [provenance](../Vendor/swift-nio-ssh/UPSTREAM.md). Ed25519 remains the only generated key type; RSA/ECDSA support imports existing OpenSSH files.

The host's installed `ssh-keygen` generates temporary test keys at runtime. Tests cover RSA 2048/4096, each ECDSA curve, unencrypted import, encrypted import with 1, 16, 31 and 32 bcrypt rounds and with the installed release's default, AES-128-CTR, missing/wrong passphrases, a cancelled unlock, unsupported round counts (0, 33 and far larger, refused by the app's check and by Citadel's parser alike) and AES-CBC, malformed/public-only input, public-key/fingerprint parity with `ssh-keygen`, encrypted representation preservation, and foreground session clearing. Portable ECDSA regressions reject mismatched curves/points, non-canonical scalars, extra public data and damaged padding. RSA component corruption is also rejected. The isolated OpenSSH fixture authenticates every imported algorithm and reads a document, with SHA-1 RSA explicitly disabled. Set `REMOTEFILES_TEST_PUBKEY_ALGORITHMS=ssh-ed25519,rsa-sha2-256,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521` to exercise SHA-256 fallback. See `PREVIEW_STATUS.md` for actual execution results and SDK/device limitations.

The preview does not ask users to remove protection from existing keys or silently substitute account passwords. If an existing encrypted key is unsupported, generate a dedicated app identity and manually authorise its public key instead.

## Importing existing identities

Choose **Settings → SSH Keys → Import Key**, then choose a file or use the native **Paste** control. Give the identity a name and enter its passphrase if encrypted. Validation finishes before anything is saved. The details screen shows the actual algorithm, canonical public key and SHA-256 fingerprint.

<img src="screenshots/simplified-ui/settings.png" width="240" alt="Settings screen listing SSH Keys, Explore Demo and the app version">

*Settings, where SSH Keys and Demo live.*

| Import | RSA | ECDSA |
| --- | --- | --- |
| <img src="screenshots/ssh-identities/import.png" width="240" alt="Import form using the native paste control"> | <img src="screenshots/ssh-identities/rsa.png" width="240" alt="Imported RSA identity with its public key and fingerprint"> | <img src="screenshots/ssh-identities/ecdsa.png" width="240" alt="Imported ECDSA P-256 identity with its public key and fingerprint"> |

*Simulator screenshots from the passing import UI test, using disposable keys generated in memory.*

The disposable RSA/ECDSA UI fixtures share their generator with `IdentitySecKeyFixtureTests`,
which generates 32 fresh SecKey RSA keys, checks their OpenSSH component invariants, imports
both algorithms, and imports the exact UTF-8 text the UI test pastes. The UI journey validates
each fixture before launching the app, uses a local-only pasteboard item, and checks the
clipboard without logging private text. On a physical device the background UI-test runner
can't write the general pasteboard (`PBErrorDomain` 10/11), so the app would paste stale text
and rightly reject it as malformed; the journey's paste step is skipped there, and
`IdentitySecKeyFixtureTests` covers the same keys on the device. On 31 October 2026 those passed
on an iPhone 17 Pro (iOS 27.2, Release), and importing real encrypted RSA and Ed25519 files
through the Files picker worked by hand.

## Secret lifecycle

Only non-secret identity metadata (ID, name, algorithm, canonical public key, fingerprint, encrypted flag, and an opaque Keychain account reference) appears in the metadata JSON. Private material is stored as a generic-password Keychain item under the app's service, with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and `kSecAttrSynchronizable = false`. Key material is never stored in UserDefaults. The explicit export flow below is the only way to save a private-key file outside Keychain. Keychain failure is an error, never a fallback to plaintext storage. This is device-local Keychain protection; it is not a claim of hardware-backed Ed25519.

An encrypted import retains its original encrypted representation in Keychain. Its passphrase is used for validation/unlock but is never retained by `IdentityStore` or persisted. An unlocked cryptographic key may be cached during the active foreground connection session. Windows on the same library share this cache. Disconnecting or backgrounding a window clears keys and pending unlocks unused by other foreground sessions. Backgrounding the last window clears them all. Changes to connections do not: editing or removing a connection, forgetting a host's or jump host's trusted key, entering or leaving Demo, and hearing that another window edited a connection this window was using all close the connection but leave unlocked keys unlocked, so a queued download or another connection that needs one doesn't ask for its passphrase again. After an edit or removal, any unlocked key that no saved connection or jump host uses any more is cleared, and an unlock of it still in progress caches nothing; unlocks of the keys that stay are not interrupted. What counts as used is the real saved library, never Demo's. Deleting a key still clears it. One consequence: if an edit points a connection at another host or account but keeps its key, the unlocked key signs in there without asking for the passphrase again, until Disconnect or backgrounding. Host-key trust is still checked explicitly for the new host. Import validation itself does not seed the session cache. The UI must clear its passphrase field after completion or dismissal, and the transport must close its authentication/session references on disconnect.

### What is wiped from memory

Importing, unlocking and exporting a key leave copies of it in memory for a moment. RemoteFiles zeroes the ones it makes before it frees them, whether the operation succeeds, fails (a wrong passphrase, a malformed key) or is cancelled, so that they don't linger where a later memory-disclosure bug or a memory capture could find them:

- the passphrase's bytes, and the AES key and IV derived from them;
- the decrypted private section, and the parts of the key taken from it;
- the decoded file of an unencrypted key, and the bytes read from a chosen key file;
- the stored form of a key while it is saved or read, and an exported file once the app releases it.

Some copies are outside the app's control and are not wiped:

- **Text.** A Swift `String` can't be wiped. That covers the passphrase as typed, and the text of a pasted or chosen key file. The app drops these as soon as it can. A key read back from Keychain to unlock or export it is handled as bytes, except for a file with white space outside ASCII in it.
- **System frameworks.** Keychain's results and Foundation's JSON coding hold the stored form of a key. For a key with a passphrase that is still encrypted. For one without, and for a Face ID copy, it is the private key.
- **Cryptography libraries.** CryptoKit, Swift Crypto and BoringSSL manage the memory of the keys they hold and of their own working. An unlocked key stays in memory for the foreground session, as above.

So an encrypted key gains the most. The wiping reduces what is left behind, and is not a promise that memory holds no trace. `SecretWipingTests` observes each wipe while the memory is still allocated, for every imported key type and for a wrong passphrase, a damaged key and a cancelled import.

## Export a private key

Choose **Settings → SSH Keys → identity → Export Private Key**. Review the protection status, acknowledge the warning, then choose **Authenticate & Save to Files**. Device-owner authentication requires Face ID, Touch ID or the device passcode before Keychain is read. The native Files picker chooses the destination; private bytes are never placed on the clipboard or sent to a sharing service by the app.

- **Imported identities:** export preserves the original OpenSSH file byte-for-byte, including its encryption and passphrase. It does not decrypt the original, export a biometric copy, change the passphrase, or unlock the connection session.
- **Generated Ed25519 identities:** export creates a standard **unencrypted** OpenSSH private-key file. RemoteFiles currently does not add a passphrase during export. The acknowledgement explicitly identifies the unencrypted file.
- **Lifecycle:** the prepared document exists in memory until the native exporter finishes or is cancelled. Backgrounding or dismissing the view cancels authentication and drops the app's document reference. The native exporter manages its own staging; the app requests owner-only permissions and complete file protection on its file wrapper. A chosen Files provider controls protection and synchronization of the destination copy.

An exported copy can outlive the app and can sync through the selected Files provider. Deleting the identity from RemoteFiles does not revoke or delete that copy. Store it securely. Not every copy in memory can be [wiped](#what-is-wiped-from-memory).

Regression coverage checks generated-key round trips, interoperability with system `ssh-keygen`, original-byte preservation for encrypted and unencrypted Ed25519/RSA/ECDSA imports, mismatched metadata rejection, deleted secrets, cancellation, and absence of an unlocked session after export. Physical-device authentication, Files-provider behavior and lock/background acceptance remain manual checks.

## Face ID unlock

Face ID unlock is opt-in per encrypted identity. After unlocking with the passphrase, choose **Use Face ID next time** (Touch ID on devices that have it):

- **What is stored:** a second Keychain item holds the unlocked signing key (Ed25519, RSA or ECDSA), never the passphrase. The encrypted original is unchanged. Existing Ed25519 secrets and biometric copies remain readable; no reimport or migration is needed.
- **Where:** a separate service, with `kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly` and `kSecAttrSynchronizable = false`. It never leaves the device, and it is unreadable when the device has no passcode.
- **Who can read it:** access control `.biometryCurrentSet`, so only the faces or fingers enrolled when it was saved. Adding or removing one makes the item unreadable, and the device passcode cannot read it.

On the next connection the unlock sheet asks for Face ID automatically. Windows unlocking the same key together share one prompt.

| Turning it on | Next connection | SSH Keys |
| --- | --- | --- |
| <img src="screenshots/face-id/unlock-sheet.jpg" width="240" alt="Unlock sheet with Use Face ID next time switched on"> | <img src="screenshots/face-id/face-id-prompt.jpg" width="240" alt="Unlock sheet asking for Face ID automatically"> | <img src="screenshots/face-id/key-details.jpg" width="240" alt="Key details showing Face ID Unlock On with Turn Off"> |

*Simulator screenshots with a throwaway test key and simulated Face ID.*

- **Cancelled or failed Face ID:** the passphrase field stays available.
- **Unusable copy** (enrolment changed or item missing): the sheet says so, and the passphrase unlocks the original; Face ID can be turned on again from the same sheet.
- **Copy that doesn't match the identity's public key:** never used, and deleted.

A Face ID unlock fills the same foreground-session cache as a passphrase unlock, so backgrounding the last window clears it, and an unlock interrupted by backgrounding caches nothing. **SSH Keys → identity → Turn Off Face ID Unlock** deletes the copy. Deleting an identity deletes its Face ID copy first and keeps the identity if that fails.

At rest this copy is protected by Face ID rather than by the passphrase. Generated identities have no passphrase, so their key is protected by the device unlock alone.

Tests use a fake biometric store for the unlock rules, and the hosted iOS suite stores, detects without prompting, and deletes a real item. Three opt-in checks need extra setup:
- **`testSimulatedFaceIDReadsTheStoredKey`:** reads a stored item through a real Face ID prompt. The Simulator needs Face ID enrolled, and the host sends `com.apple.BiometricKit_Sim.pearl.match` via `xcrun simctl spawn … notifyutil -p`.
- **`testCancellingFaceIDDismissesThePromptWithoutReading`:** same setup without sending a match; cancelling must close the prompt without reading the item.
- **`testSimulatedEnrolmentChangeInvalidatesTheStoredKey`:** needs a physical device. The Simulator's biometric domain state does not change when enrolment is toggled, so it cannot show the invalidation. On a physical iPad a read before any change succeeded, and after an alternate appearance was added the read was refused even though Face ID matched ([18 November iPad session](REAL_SERVER_ACCEPTANCE.md#18-november-2026-ipad-session)).

## Secure Enclave keys

On a device with a Secure Enclave, **Settings → SSH Keys → Generate Key** offers a second key type, **Secure Enclave**. The key is an ECDSA P-256 key (`ecdsa-sha2-nistp256`), which every OpenSSH server accepts. It is created inside the Secure Enclave and is used there: the app sends data to be signed and gets back a signature. The private key can't be read, exported, copied or backed up, even by RemoteFiles. Keychain holds only an encrypted handle that this device's Secure Enclave alone can use, with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` like the other keys. Ed25519 stays the default, because the Secure Enclave doesn't support it and its keys can be exported.

- **Asking before use:** on by default, and fixed when the key is created. RemoteFiles then asks for Face ID, Touch ID or the device passcode before the key is first used after it returns to the foreground. As with a passphrase or Face ID unlock, the key stays unlocked for that foreground session, and Disconnect or backgrounding locks it again. The prompt appears before the connection opens, and the confirmed authentication goes with the key, so signing never waits for a prompt on the network thread. If you decline, choose **Try Again** to ask again in that session. Without this option, the key works whenever the device is unlocked, like a generated Ed25519 key.
- **What can't be done:** **Export Private Key** isn't offered, and Face ID unlock doesn't apply, because there is no passphrase. A new device, or this one after it is erased, can't use the key. Generate a key there and add its public key to the server; the old one keeps working on this device until it is deleted.
- **Where it isn't available:** the Simulator, and devices without a Secure Enclave, show only Ed25519. A Secure Enclave key whose handle can't be opened, for example one restored to another device, fails with a message saying to generate a new key.

This covers keys held by the device itself. Security keys such as a YubiKey (`sk-ssh-ed25519@openssh.com`, `sk-ecdsa-sha2-nistp256@openssh.com`) are still not supported.

The [Secure Enclave acceptance](../Tests/SecureEnclaveAcceptance/README.md) suite uses the real Secure Enclave. It signs in to the isolated OpenSSH fixture with a new key, checks that sshd accepted that key, and checks that export is refused. It then opens the key again from a new store and deletes it. A second test verifies signatures after a person confirms and observes the system prompt. Both passed on a Mac mini on 1 December 2026. The same night, on an iPhone 17 Pro, a Secure Enclave key generated in the app signed in to OpenSSH 10.2. Face ID was asked once per foreground session, as described above.

The [2 December M5 iPad Pro hardware result](SECURE_ENCLAVE_IPAD_ACCEPTANCE.md#2-december-2026-hardware-result) covers Keychain persistence, per-window confirmation, backgrounding, export refusal and replacement after revocation. The [3 December retest](SECURE_ENCLAVE_IPAD_ACCEPTANCE.md#3-december-2026-cancellation-retest) verified that one dismissal ends the attempt and **Try Again** starts a fresh confirmation.

## Composite post-quantum identity (prototype)

OpenSSH 10.6 added a user key that is two keys used together: `ssh-mldsa44-ed25519`, an ML-DSA-44 key ([FIPS 204](https://csrc.nist.gov/pubs/fips/204/final)) and an Ed25519 key. A signature is valid only if both halves are, so forging one needs both schemes broken. The [key exchange](#key-exchange) already protects a recorded session against a future quantum computer; this would protect the sign-in itself.

RemoteFiles has a private prototype that imports one such key and signs in with it. **It is switched off in every build of the app, Release and Debug, pending a security review.** `IdentityStore`'s public initialiser, the only one the app can call, leaves it off; importing such a file says the key type isn't supported in this build and saves nothing, and a store without the switch cannot unlock one either. Tests turn it on through an initialiser that only `@testable` code can see. Ed25519 remains what **Generate Key** makes.

What the prototype does when switched on:

- **Imports** a single unencrypted or passphrase-protected OpenSSH `ssh-mldsa44-ed25519` private key. Both public halves are derived from the file's two seeds and must equal both copies the file carries before anything is saved. The original file is kept in Keychain as for other imports, and the metadata holds only the public key, 1,371 bytes on the wire, and its fingerprint.
- **Signs in** with that key and no other: one offer, and a refusal ends the attempt. Nothing falls back to one half of the key, another identity or a password.
- **Changes nothing else it offers a server.** The key type is not registered with the SSH stack, so the host-key algorithms, ciphers and key exchanges the app proposes are the same before and after.

What it leaves out, each refused rather than half-working: generating such a key, certificates, agents, host keys of this type, a Face ID copy (the toggle isn't offered, and a stored copy is never read), Secure Enclave storage, installing the public key on a server (the action isn't offered and the request can't be made), and any export other than the original file. A key written by OpenSSH 10.4 or 10.5 under the earlier `ssh-mldsa44-ed25519@openssh.com` name is refused with a message to generate it again; it is never relabelled.

The ML-DSA-44 arithmetic is BoringSSL's, from the pinned Swift Crypto package; the app adds only a thin adapter and the composite construction. Neither has an independent audit RemoteFiles has verified. [Provenance and the wire format](../Vendor/Citadel/UPSTREAM.md#composite-ml-dsa-44--ed25519-user-identity-prototype-disabled-in-the-app) are in the vendor notes.

Tests check the arithmetic and the construction against RFC 10073's published vectors, the importer against malformed and mismatched files, and the whole path against a privately built OpenSSH 10.6p2 in a sandbox with no network beyond loopback: the release's default policy, a server that accepts only this key type, a server that excludes it, jump hosts, a required post-quantum key exchange, a changed host key and re-keying during a read. OpenSSH and the app also verify each other's detached signatures. See the [matched OpenSSH suite](DEVELOPMENT.md#matched-openssh-suite). OpenSSH 10.5p1, which lists only the experimental type, refuses the key after its one offer, and a key its `ssh-keygen` made is refused on import.

On 22 December 2026 an iPhone 17 Pro and an iPad Pro 11-inch (M5), both on iOS 27.3, ran a Release build of these tests through the [device lab](DEVICE_LAB.md#suites). Each imported a plain and a 32-round encrypted key, signed in to macOS's own OpenSSH 10.6p1 with both and read an 8 MiB file back intact; the server's log named both keys and `mlkem768x25519-sha256`. An earlier run that day did the same from the iPhone against OpenSSH 10.6p2. A composite signature took 0.33–0.35 ms at the median and 2.0 ms at worst of 200 on each device, against 0.05 ms for Ed25519, and unlocking the encrypted key took 0.2 s. Jump hosts, re-keying and changed host keys have run only on the Mac.

## Public keys and host trust

Public keys use NIOSSH's canonical OpenSSH serialisation, including the SSH algorithm and length-prefixed wire representation. SHA-256 fingerprints hash that full SSH public-key wire representation; they do not hash a raw Curve25519 public byte array.

Fingerprints and public keys are shown in monospaced, selectable text typeset as non-linguistic content (`zxx`). Long values wrap between any two characters without the hyphen iOS otherwise adds to wrapped English words, so every visible character belongs to the value. Copied text and VoiceOver labels use the unchanged string. `FingerprintWrapTests` checks the laid-out glyphs at narrow widths and large Dynamic Type sizes.

Trust is scoped to normalised hostname/address and port. Unknown keys block connection and expose a fingerprint for explicit acceptance. Trusted keys persist atomically in a separate versioned metadata document. A changed key blocks and cannot be overwritten by the unknown-key acceptance method. Reset removes trust; a subsequent connection must still be independently verified and explicitly accepted. A corrupt trust document blocks loading rather than silently discarding previous trust. The asynchronous transport validator completes without holding a networking event loop open for UI interaction.

## Key exchange

Every connection, jump hosts and public-key installation included, offers two post-quantum hybrids first: `mlkem768x25519-sha256`, then `sntrup761x25519-sha512` under its current name and its older name `sntrup761x25519-sha512@openssh.com`. The classical `ecdh-sha2-nistp384`, `ecdh-sha2-nistp256`, `ecdh-sha2-nistp521`, `curve25519-sha256` and `curve25519-sha256@libssh.org` follow. The server takes the first of these it also supports:

| Server | Agreed exchange |
| --- | --- |
| OpenSSH 9.9 or later | `mlkem768x25519-sha256` (OpenSSH's preference since 10.0) |
| OpenSSH 8.5 to 9.8, for example Ubuntu 22.04 (8.9) and Debian 12 (9.2) | `sntrup761x25519-sha512@openssh.com` |
| Older OpenSSH, and servers with neither hybrid | A classical exchange, as before |

Both hybrids have the same shape. The client sends a post-quantum public key and an X25519 public key; the server replies with a ciphertext for the first and its own X25519 key. The shared secret is a hash of both secrets, so someone who records a session now can decrypt it later only by breaking both the post-quantum scheme and X25519. A quantum computer breaks X25519, not the lattice schemes. Identity keys are a different case: a signature forged later cannot reach into a session that has ended, so they protect only logins made after such a computer exists, and replacing them then is enough.

- **`mlkem768x25519-sha256`** follows [draft-ietf-sshm-mlkem-hybrid-kex](https://datatracker.ietf.org/doc/draft-ietf-sshm-mlkem-hybrid-kex/): ML-KEM-768 ([FIPS 203](https://csrc.nist.gov/pubs/fips/203/final)) from CryptoKit (iOS 26 and macOS 26 or later), with SHA-256.
- **`sntrup761x25519-sha512`** follows [draft-josefsson-ntruprime-ssh](https://datatracker.ietf.org/doc/draft-josefsson-ntruprime-ssh/): Streamlined NTRU Prime 761, with SHA-512. It rests on a different lattice problem from ML-KEM's (NTRU over a ring chosen to avoid the structure of the rings ML-KEM uses), so it is an alternative if attacks on ML-KEM's structure improve. CryptoKit has no implementation; the app carries OpenSSH's public-domain copy of the reference code from SUPERCOP, unchanged.

Both are local additions to the vendored SwiftNIO SSH ([provenance](../Vendor/swift-nio-ssh/UPSTREAM.md)).

### Seeing and requiring it

**Connection Details**, in a folder's actions menu beside **Disconnect**, shows the key exchange of the open connection, as **Post-quantum** or **Classical**, by its readable and its SSH name. Behind a jump host it shows both hops. A classical jump hop exposes only the outer tunnel, because the server's session inside it has its own key exchange, but it is still shown as classical. The name is the one the SSH stack agreed with the server, recorded for each hop when the connection was set up, and again at any later re-key.

**Require Post-Quantum Key Exchange**, under **Advanced** in the connection form, makes that connection offer only the hybrids, to the server and to its jump host. A server with neither is refused before anything is signed, with a message naming the OpenSSH versions that have them. A server refused for another reason, such as no AES-GCM cipher, gets the usual message, because the SSH stack now says when negotiation failed on the key exchange specifically. **Install Public Key on Server** follows the setting of the connection it was opened for while its server is the target, so the account password is never sent over a classical exchange. The setting is off by default: RemoteFiles always prefers a hybrid, and turning it on only refuses servers that have none.

RemoteFiles advertises both strict key exchange marker families from the
[IETF draft](https://datatracker.ietf.org/doc/html/draft-ietf-sshm-strict-kex-03#section-3).
With a matching peer it checks initial packet order and resets the packet sequence after each
direction's `NEWKEYS`, including on rekey. The AES-GCM policy applies to every peer.

ML-KEM-1024 hybrids such as the draft's `mlkem1024nistp384-sha384` give a higher security level, but OpenSSH 10.6 doesn't offer one, so a server would rarely agree.
