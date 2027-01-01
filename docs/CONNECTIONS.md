# Connections and security

[Documentation](README.md) · [RemoteFiles](../README.md)

Connect to an existing SSH/SFTP server, verify its identity, and understand how RemoteFiles handles credentials and local state.

## Before you connect

The connection form shows what every connection needs. **Advanced** holds the SSH port, the jump host and **Require Post-Quantum Key Exchange**; it opens by itself when editing a connection that uses any of them. A folder's actions menu has **Connection Details**, which shows whether the open connection's key exchange is post-quantum; see [seeing and requiring it](KEY_SUPPORT.md#seeing-and-requiring-it). Choose **Edit Connection** in those details to change the saved settings. **Before you connect** summarises the requirements below, including a Tailscale tip. Connections saved with the former **Show Tailscale Setup Tips** option keep that stored value, which never changed how the app connects.

<img src="screenshots/simplified-ui/connection.png" width="240" alt="Add Connection form with Server and SSH identity sections, and Advanced expanded to show only the SSH port and Use Jump Host">

*Simulator screenshot of a new connection with Advanced expanded.*

You'll need:

- An SSH server with SFTP enabled and an account that can read the files you want.
- A network route from the device to the server.
- A sign-in method the server accepts and a trusted way to check its host-key fingerprint.

RemoteFiles cannot turn on SSH or make the server reachable for you.

Browsing is read only; [renaming, moving, deleting and editing](FILE_MANAGEMENT.md) write only what you ask for. The optional [public-key installer](PUBLIC_KEY_INSTALLATION.md) is a separate operation that can add a key to the selected account's `~/.ssh/authorized_keys` after your confirmation.

## Set up a connection

1. **Enable SSH and SFTP.** On macOS, use **System Settings → General → Sharing → Remote Login**. On Linux or another Unix system, enable OpenSSH and its SFTP subsystem using that system's documentation. Keep the server awake and reachable, and ensure the account can read the project directory.

2. **For SSH Key, create or import an identity.** In RemoteFiles, choose **Add Connection → Generate or Import Key**. Prefer a dedicated generated Ed25519 identity and copy or share its **public** key. Append it to the account's `~/.ssh/authorized_keys` on the server (directory permission 700; file permission 600). Never copy a private key into that file.

   If the server already supports SSH password authentication, **Settings → SSH Keys → select identity → Install Public Key on Server** can append the public key after host verification and explicit confirmation.

3. **Check the network route.** For example, to use Tailscale away from home, install and sign in independently on both devices, then use the server's MagicDNS hostname or Tailscale IP. Tailnet policy must permit the SSH port (22 by default). This is ordinary OpenSSH over Tailscale, not the separate Tailscale SSH service; no router port forwarding is needed. RemoteFiles uses the network path iOS provides to the hostname you enter.

4. **Enter connection details.** Enter a display name, the hostname or IP address alone, the account username and your authentication method. Leave out URL schemes and `user@`. Set the SSH port (1–65535) and any jump host under **Advanced**. If **Save** is unavailable, check the hints beside the fields and below **Advanced**. Leave the starting directory blank for the server’s default directory, enter an absolute path, or use a home-relative path such as `~/Projects`.

   RemoteFiles resolves `~` and `~/` on the server to open its default directory. For `~/Projects`, RemoteFiles asks the SFTP server for the account's home with `REALPATH "."` and opens `Projects` there. It rejects other accounts’ names such as `~alex`, doubled slashes and `.` or `..` components in a home-relative path. It also rejects control characters in the home-relative path or in the home directory returned by the server.

5. **Verify the host.** Compare the displayed server SHA-256 fingerprint through a trusted channel before accepting it. For example, on an OpenSSH server:

   ```sh
   ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub -E sha256
   ```

   Choose the public file for the algorithm presented and the server's configured host-key location. Accept trust only when the fingerprints match.

6. **Test or save.** Choose **Test Connection** to sign in and list the starting directory before saving. The test uses its own connection and asks separately for any password, key passphrase or second factor. When the test ends, its credentials are discarded. Accepting a host key records your trust decision. Testing leaves your draft unsaved and your browsing session alone. Choose **Save** when ready. You can also save without testing.

7. **Open a file.** Open a folder and choose **Folder actions → Add Favourite**. Open a `.md` report and try **Rendered / Source**, **Copy Source** and **Refresh** from its actions menu.

## Choose Authentication

- **SSH Key** uses a generated or imported identity. Existing connections keep this setting. Unlock an encrypted private key with its **private-key passphrase**. If the server accepts the key and asks for another factor, answer the separate interactive challenge.
- **Password** asks for your **account password** after host verification and only if the server offers password login. If it offers only keyboard-interactive login, you see its actual questions instead. A rejected password ends the attempt.
- **Interactive (2FA)** follows the server’s sign-in questions, including PAM and one-time codes. If a notice asks you to approve a sign-in on another device, follow its instructions. The notice stays visible while the server waits. You can cancel at any time. The server chooses whether each answer is visible. Check the account and server before answering. Never give a server your private-key passphrase.

An accepted account password can be reused in the same foreground window for the same connection. Interactive answers are used once. Neither is saved. Disconnecting, backgrounding that window, editing or removing the connection, or resetting host trust clears the password and cancels outstanding questions. Failed sign-ins clear the password too. A jump host still needs its own SSH key and can request a second factor. Its challenge is labelled **Jump Host**.

## If a connection fails

SSH login uses the configured connection timeout, including when connecting through a jump host. Time spent answering sign-in prompts adds up to two minutes in total. The first connection on a local network may require iOS Local Network permission. A timeout alone does not tell you what failed. Check that the server is awake, SSH and SFTP are running, the hostname and port are correct, any VPN or tunnel is connected, network policy permits access, and the app has Local Network permission if needed. If you declined it, turn RemoteFiles on in Settings → Privacy & Security → Local Network.

If the app says it and the server have no secure connection method in common, ask the administrator to check the server's encryption, key exchange and host key. RemoteFiles supports AES-GCM (`aes256-gcm@openssh.com` or `aes128-gcm@openssh.com`) or ChaCha20-Poly1305 (`chacha20-poly1305@openssh.com`) with strict key exchange. It also needs Curve25519 or elliptic-curve Diffie-Hellman key exchange and an Ed25519 or ECDSA host key. It does not fall back to weaker algorithms. See [server compatibility](SERVER_COMPATIBILITY.md#nas-stand-ins-9-november-2026).

If a host key changes, stop and verify the new fingerprint through a trusted channel before resetting trust. A changed key can be legitimate, but can also mean you reached a different server.

If the connection requires a post-quantum key exchange and the server, or its jump host, has none, the message says so and names the OpenSSH versions that have one (9.9 for `mlkem768x25519-sha256`, 8.5 for `sntrup761x25519-sha512`). Update the server, or turn off **Require Post-Quantum Key Exchange** under **Advanced**.

The folder screen distinguishes connecting, checking the host key, signing in, opening SFTP and listing a folder. If sign-in succeeded but the starting folder is missing or unreadable, **Open Home** opens the server's default directory without changing the saved path. Use **Edit Connection** to change that path or **Try Again** to repeat the request.

In **Test Connection**, **Copy Diagnostics** reports the port category, whether a jump host and a custom starting directory are configured, and a short error category. It redacts both hostnames.

On the folder screen, **Copy Diagnostics** copies the host and port, any jump host and port, the type of path requested, the failed stage, known key exchange algorithms and a short error summary. Check the hostnames before sharing. Both reports omit connection names, path components, accounts, passwords, interactive prompts and answers, key material and raw server messages. Copies stay on this device and expire after ten minutes.

## Keys and trust

Generated Ed25519 keys, Secure Enclave keys that can't leave the device, and verified OpenSSH Ed25519, RSA and ECDSA import formats are documented in [KEY_SUPPORT.md](KEY_SUPPORT.md). Imports accept extensionless files and explicit paste. Encrypted originals remain encrypted in Keychain; windows on one library share an unlocked key. Disconnecting or backgrounding a window locks keys that no remaining foreground connection or transfer uses. The last window to enter the background locks every key. Deleting a key locks it in all windows. Editing or removing a connection, forgetting trusted host keys and entering or leaving Demo do not lock keys other connections use; after an edit or removal only a key no saved connection or jump host uses any more is locked. A connection edited to another host or account that keeps its key connects there without asking for the passphrase again, though host-key trust is still explicit. Passphrases are never persisted. Optional Face ID unlock keeps an unlocked copy readable only with the currently enrolled Face ID; see [Face ID unlock](KEY_SUPPORT.md#face-id-unlock). Keychain uses `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, with synchronisation disabled. This does not imply hardware-backed Ed25519 protection; only [Secure Enclave keys](KEY_SUPPORT.md#secure-enclave-keys) are hardware-backed.

**Lock the app.** A generated key, or one imported without a passphrase, needs nothing beyond an unlocked phone, and RemoteFiles has no lock of its own. iOS has one for any app: on the Home Screen, touch and hold the RemoteFiles icon, tap **Require Face ID** (or **Touch ID** or **Passcode**), and tap it again to confirm. iOS then asks each time the app is opened, and locks it again when you leave it. See [Lock or hide an app on iPhone](https://support.apple.com/guide/iphone/lock-or-hide-an-app-iph00f208d05/ios) in Apple's iPhone User Guide.

Unknown hosts require explicit trust. Changed host keys block before account authentication. A server behind a jump host has its own trusted key for that route (see [jump hosts](JUMP_HOSTS.md)). The reset flow removes trust and requires another verification; it does not silently accept the new key. Every reset, from a connection's settings or from the **Host Key Changed** sheet, also disconnects, stops downloads through that server, and removes what was kept from it on the device: the saved search indexes of each connection that reaches it, and previewed images, PDFs and media. Whatever is trusted next is not shown or searched as the server before it. Deleting a connection removes its previewed files too, and forgets its server's trusted key, and its jump host's, when no other connection uses them: a key can only be reset from a connection, so one left behind could never be removed. If the connection has downloads, deleting it asks whether to remove them or keep them in **Downloads**. A key used by a saved connection cannot be deleted.

Profiles, favourites, recent references, and public identity metadata are stored atomically in Application Support. A device backup includes them and the trusted host keys, so a restored device keeps its connections; it does not include private keys, which never leave the device's Keychain, so each key has to be imported again. Reading positions and each folder's sort choice hold remote paths and are kept out of backups; both are stored with complete file protection. Private material stays in Keychain unless you explicitly [export a private key](KEY_SUPPORT.md#export-a-private-key). Recent files are references, not persistent offline copies. Swipe a recent entry and choose **Remove from Recents** to remove its saved reference; the remote file and favourites remain. The same action is available to VoiceOver. **Disconnect** returns Home, clears the navigation stack and cancels pending session work. In-memory cache is bounded to 48 prepared directory listings (40,000 names) and at most four documents / 6 MiB. Everything is cleared on memory warnings or disconnect, and a connection failing a host-key or key check forgets its listings. Backgrounding releases documents and any listings read with an account password, interactive sign-in or a passphrase-protected key; the rest are checked with the server when next shown. Returning to a cached folder preserves its scroll position without a new listing; use pull-to-refresh or **Refresh** to check for remote changes. Each window closes its browsing connections on backgrounding. A separately requested managed download may keep its already-authenticated SSH transport while iOS grants continued processing; it disconnects when finished, interrupted or explicitly disconnected. See [downloads](DOWNLOADS.md).

## Jump hosts

Connections can optionally reach the SFTP destination through one SSH bastion, with separate identity and fingerprint verification for each endpoint. See [jump-host setup and policy](JUMP_HOSTS.md).
