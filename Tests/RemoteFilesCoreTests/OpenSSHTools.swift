import Foundation

/// The OpenSSH programs tests start themselves.
///
/// They are the system's unless `scripts/test-openssh.sh` runs with `REMOTEFILES_OPENSSH_SUITE`,
/// which names one privately built release for all of them so no test mixes two versions.
enum OpenSSHTools {
    static var sshd: String { path("REMOTEFILES_OPENSSH_SSHD", system: "/usr/sbin/sshd") }
    static var keygen: String { path("REMOTEFILES_OPENSSH_KEYGEN", system: "/usr/bin/ssh-keygen") }
    static var sftpServer: String { path("REMOTEFILES_OPENSSH_SFTP_SERVER", system: "/usr/libexec/sftp-server") }
    /// The pinned release in use, such as `10.6p2`, or `nil` with the system's OpenSSH.
    static var suite: String? { ProcessInfo.processInfo.environment["REMOTEFILES_OPENSSH_SUITE"].flatMap { $0.isEmpty ? nil : $0 } }
    /// The `sshd` of the release before the suite's, when the run asked for one (`REMOTEFILES_OPENSSH_PREVIOUS`).
    static var previousSSHD: String? { ProcessInfo.processInfo.environment["REMOTEFILES_OPENSSH_PREVIOUS_SSHD"].flatMap { $0.isEmpty ? nil : $0 } }

    private static func path(_ variable: String, system: String) -> String {
        ProcessInfo.processInfo.environment[variable].flatMap { $0.isEmpty ? nil : $0 } ?? system
    }
}
