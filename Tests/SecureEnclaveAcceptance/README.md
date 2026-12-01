# Secure Enclave acceptance

`SecureEnclaveIdentityTests` checks Secure Enclave identities in `IdentityStore` with a software stand-in,
because CI machines and the Simulator have no Secure Enclave. This opt-in suite uses the real one: it
creates a key, signs in to the isolated OpenSSH fixture with it, confirms that sshd accepted that key, that
it can't be exported, that a new store opens it again from its handle, and that deleting it removes it. A
second test, which needs a person, checks that a key requiring user presence asks once, before signing.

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

To check user presence, run `testUserPresenceIsAskedBeforeSigningAndOnlyOnce` with
`SECURE_ENCLAVE_USER_PRESENCE=1` at an unlocked Mac, and confirm with Touch ID or the password when
`CONFIRM NOW` is printed.

## Run on an iPhone or iPad

Copy the file into the hosted `RemoteFilesTests` target of a snapshot, as for
[device acceptance](../DeviceAcceptance/README.md), and give the fixture's address with
`TEST_RUNNER_REMOTEFILES_SFTP_FIXTURE`, `TEST_RUNNER_REMOTEFILES_SFTP_PORT` and
`TEST_RUNNER_REMOTEFILES_SFTP_USER`. The fixture's directory must be readable where the test runs, so
on a phone run only the user-presence test and check sign-in in the app instead: generate a Secure
Enclave key in **Settings → SSH Keys → Generate Key**, install its public key, and connect.
