# RemoteFiles documentation

[← Project overview](../README.md)

Choose a guide by what you want to do.

> **Reading the evidence:** Feature guides explain behavior and limits. Investigation and acceptance records also contain dated results; those results are not claims about the current build.

## Use the app

- [Connect to a server](CONNECTIONS.md): what you need, authentication, host-key trust and local data.
- [Use a jump host](JUMP_HOSTS.md): connect through one SSH bastion and verify both hosts.
- [Manage SSH keys](KEY_SUPPORT.md) or [install a public key](PUBLIC_KEY_INSTALLATION.md) on a compatible server. Installation is a separately confirmed server change; browsing is read only.
- [Browse and search folders](FOLDER_BROWSING.md): sorting, hidden files, symbolic links and search limits.
- [Server compatibility](SERVER_COMPATIBILITY.md): verified implementations, session-channel limits and reproducible acceptance.
- [Read and preview files](READER.md): supported formats, navigation, source, sharing and size limits.
- [Manage downloads](DOWNLOADS.md): queues, progress, retry, Files export and background SSH transfers.
- [Upload files and copy between servers](TRANSFERS.md): what is written and where, taken names, retry and limits.
- [Rename, move, delete and edit](FILE_MANAGEMENT.md): what each does on the server, the text editor, what saving keeps, and limits.
- [Save files and folders for offline use](OFFLINE_FILES.md): snapshots, updates, storage limits and offline links.
- [Use the iPad workspace](IPAD.md): navigate the library, folder and reader in different window sizes, with several servers connected at once.

For a closer look at specific behavior, see [rich Markdown](MARKDOWN_RENDERING.md), [document links](DOCUMENT_LINKS.md), [saving original files](ORIGINAL_EXPORT.md), [remote Markdown images](REMOTE_IMAGES.md), [audio and video](AUDIO_VIDEO.md), [static HTML](HTML_PREVIEWS.md), [certificates](CERTIFICATE_PREVIEWS.md) and [private keys in text files](PRIVATE_KEYS_IN_TEXT.md).

## Build, change and verify the app

- [Build and test](DEVELOPMENT.md): Xcode, signing, fixtures and local commands. Run shell examples from the repository root.
- [Working on the shared Mac and reviewing merge-gate changes](../AGENTS.md).
- [CI policy](CI.md): which lanes run, timing and how to reproduce them.
- [CI history](CI_HISTORY.md): dated investigations of past CI failures and timing baselines.
- [Automated acceptance](AUTOMATED_ACCEPTANCE.md): runner usage, required results, allowed skips and evidence.
- [Device lab](DEVICE_LAB.md): build, install and test on a paired iPhone or iPad with a fixture server, network faults and evidence, and what still needs a person.
- [Manual acceptance](MANUAL_ACCEPTANCE.md), [real-server acceptance](REAL_SERVER_ACCEPTANCE.md) and [device permissions and lifecycle](DEVICE_PERMISSIONS_LIFECYCLE.md): device and network checks that automated tests do not replace.
- [Release to TestFlight](TESTFLIGHT.md): the explicit release command, Xcode Cloud configuration, build numbers and export compliance.
- [App icon](APP_ICON.md): assets, appearance variants and export workflow.

## Understand decisions and history

- [Project status](../PREVIEW_STATUS.md) records dated build and acceptance results; [roadmap](../ROADMAP.md) describes deferred work.
- [SSH transport investigation](SSH_SPIKE.md) and [renderer investigation](RENDERER_SPIKE.md) document earlier dependency choices and their verification.
- [Performance](PERFORMANCE.md): what limits each operation, measured results and how to benchmark a change.
- [Reader performance](READER_PERFORMANCE.md) describes measured changes in rendering and layout.
- [Citadel local maintenance and optional release migration](CITADEL_UPSTREAM.md).
- Vendored dependency provenance: [Citadel](../Vendor/Citadel/UPSTREAM.md) and [Textual](../Vendor/Textual/UPSTREAM.md).
