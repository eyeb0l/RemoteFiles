# Secure Enclave acceptance

`SecureEnclaveIdentityTests` checks Secure Enclave identities in `IdentityStore` with a software stand-in,
because CI machines and the Simulator have no Secure Enclave. This opt-in suite uses the real one: it
creates a key, signs in to the isolated OpenSSH fixture with it, confirms that sshd accepted that key, that
it can't be exported, that a new store opens it again from its handle, and that deleting it removes it.
In the optional confirmation test, XCTest verifies the signatures and a person observes when and how
often the system asks for confirmation.

It is outside the default target: missing hardware or configuration fails rather than skips.

## Run on a Mac with Apple silicon

```sh
snapshot=$(mktemp -d /private/tmp/remotefiles-secure-enclave.XXXXXX)
git archive HEAD | tar -x -C "$snapshot"
cp Tests/SecureEnclaveAcceptance/SecureEnclaveAcceptanceTests.swift "$snapshot/Tests/RemoteFilesCoreTests/"
cd "$snapshot"
scripts/test-openssh.sh swift test --filter SecureEnclaveAcceptanceTests/testSecureEnclaveKeySignsInToOpenSSHAndNeverLeavesTheDevice
```

The app creates keys that work only while the device is unlocked. A locked Mac refuses to create those
(`errSecInteractionNotAllowed`, -25308), so for an unattended run add
`SECURE_ENCLAVE_ACCESSIBILITY=afterFirstUnlock`; nothing else changes.

To check user presence, run `testConfirmedKeySignsAndCanBeReused` with
`SECURE_ENCLAVE_USER_PRESENCE=1` at an unlocked Mac, and confirm with Touch ID or the password when
`CONFIRM NOW` is printed. Record whether it asked once, before signing, and whether obtaining and using
the cached key asked again.

## Run on an iPhone or iPad

The [M5 iPad Pro procedure](../../docs/SECURE_ENCLAVE_IPAD_ACCEPTANCE.md) gives commands for the hosted hardware test and a separate app
build. The hosted `testKeychainHandleReopensOnDeviceAndRefusesExport` needs an unlocked device and
uses a unique Keychain service. It requires no server or interaction during the test. The OpenSSH
XCTest above runs on the Mac, where it can read the loopback fixture's files and log. On iPad, sign-in
is verified in the app against a disposable OpenSSH fixture, using that fixture's log.
