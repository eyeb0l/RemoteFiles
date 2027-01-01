#if os(iOS)
import SwiftUI
import UIKit
import RemoteFilesCore

/// Keep only a category in memory. Descriptions and associated error values can contain server data.
enum DiagnosticCategory: String {
    case authentication = "SSH authentication"
    case verification = "Host verification"
    case security = "SSH security"
    case network = "Connection"
    case timeout = "Connection timeout"
    case permission = "Access denied"
    case path = "Path unavailable"
    case operation = "File operation"

    init(_ error: Error) {
        switch error {
        case is HostTrustError: self = .verification
        case RemoteFileError.authenticationFailed, is IdentityError, is ConnectionIdentityUnlockRequired: self = .authentication
        case RemoteFileError.securityFailure: self = .security
        case RemoteFileError.timedOut: self = .timeout
        case RemoteFileError.permissionDenied: self = .permission
        case RemoteFileError.invalidPath, RemoteFileError.notFound: self = .path
        case _ where SFTPRemoteFileService.isTransportFailure(error): self = .network
        default: self = .operation
        }
    }
}

struct HelpAndDiagnosticsView: View {
    let model: AppModel
    let version: String
    @State private var copied = false

    /// Allowlist counts and fixed labels. Folder error reports may include endpoints, so never reuse them here.
    var diagnostics: String {
        let profiles = model.metadata.connections
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return """
        RemoteFiles \(version)
        iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        Connections: \(profiles.count)
        SSH key: \(profiles.count { $0.authMethod == .sshKey })
        Password: \(profiles.count { $0.authMethod == .password })
        Keyboard-interactive: \(profiles.count { $0.authMethod == .keyboardInteractive })
        Last error: \(model.lastDiagnosticCategory?.rawValue ?? "None recorded")
        """
    }

    func copyDiagnostics(to clipboard: UIPasteboard = .general, now: Date = Date()) {
        SourceClipboard.copy(diagnostics, to: clipboard, now: now)
    }

    var body: some View {
        List {
            Section("Troubleshooting") {
                DisclosureGroup("Connecting & ~ Paths") {
                    Text("Enter the hostname or IP address alone. Set the SSH port under Advanced. Check your network or VPN and confirm SFTP is enabled.")
                    Text("Leave the starting directory blank or use ~ for home. Try ~/Projects for a folder inside it. If a folder won’t open after sign-in, choose Open Home and check the path and permissions.")
                }
                DisclosureGroup("SSH Keys & 2FA") {
                    Text("Generate or import a key in Settings → SSH Keys. Install its public key on the server for your account. Keep the private key on your device.")
                    Text("A passphrase unlocks a key. A password signs in to an account. For a second factor, answer the server’s prompt with a fresh code.")
                }
                DisclosureGroup("Host Trust & Post-Quantum Security") {
                    Text("Check the host key fingerprint with the server administrator over a separate channel. Stop if it changes unexpectedly.")
                    Text("Check the negotiated exchange in Connection Details. Require Post-Quantum Key Exchange under Advanced needs support on both the destination and any jump host.")
                }
                DisclosureGroup("Transfers & Offline Access") {
                    Text("Check free space and destination permissions. If a transfer stops, reconnect, open Transfers and retry. Keep the app open for long transfers.")
                    Text("Choose Keep Offline before disconnecting and wait for it to finish. Open the saved copy in Offline Files. Recents only remembers locations.")
                }
            }
            Section {
                Button("Copy Diagnostics", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    copyDiagnostics()
                    copied = true
                }
                if copied { Text("Copied to this device for 10 minutes.").foregroundStyle(.secondary) }
            } footer: {
                Text("Includes app and OS versions, counts by sign-in method, and the last error category in this window. No server addresses, accounts, paths or credentials. The copy stays on this device and expires after 10 minutes.")
            }
        }
        .navigationTitle("Help & Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
