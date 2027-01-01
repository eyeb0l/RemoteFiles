#if os(iOS)
import SwiftUI
import RemoteFilesCore

struct ConnectionEditor: View {
    @Bindable var model: AppModel
    let existing: ConnectionProfile?
    @Environment(\.dismiss) private var dismiss
    @State private var initialized = false
    @State private var edited = false
    @FocusState private var nameFocused: Bool
    @State private var name = ""
    @State private var host = ""
    @State private var username = ""
    @State private var port = "22"
    @State private var directory = ""
    /// No longer shown, but kept so saving an older connection doesn't change it.
    @State private var tailscale = false
    @State private var authMethod = ConnectionAuthMethod.sshKey
    @State private var identityID: UUID?
    @State private var resetTrust = false
    @State private var saving = false
    @State private var useJumpHost = false
    @State private var jumpHost = ""
    @State private var jumpPort = "22"
    @State private var jumpUsername = ""
    @State private var jumpIdentityID: UUID?
    @State private var resetJumpTrust = false
    @State private var installWhenSaving = false
    @State private var installation: ConnectionKeySetup?
    @State private var pendingInstallSave: ConnectionProfile?
    @State private var advancedExpanded = false
    @State private var requirePostQuantum = false

    private struct ConnectionKeySetup: Identifiable {
        let profile: ConnectionProfile
        let identity: IdentityMetadata
        var id: UUID { profile.id }
    }
    private var connection: ConnectionProfile? {
        guard authMethod != .sshKey || identityID != nil, let targetPort = Int(port) else { return nil }
        let hop: JumpHost?
        if useJumpHost {
            guard let jumpIdentityID, let hopPort = Int(jumpPort) else { return nil }
            hop = JumpHost(host: jumpHost.trimmingCharacters(in: .whitespacesAndNewlines), port: hopPort,
                           username: jumpUsername.trimmingCharacters(in: .whitespacesAndNewlines), identityID: jumpIdentityID)
        } else { hop = nil }
        return ConnectionProfile(id: existing?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                 host: host.trimmingCharacters(in: .whitespacesAndNewlines), port: targetPort,
                                 username: username.trimmingCharacters(in: .whitespacesAndNewlines), identityID: identityID, authMethod: authMethod,
                                 startingDirectory: directory, usesTailscale: tailscale, jumpHost: hop,
                                 requiresPostQuantumKeyExchange: requirePostQuantum)
    }
    private var valid: Bool {
        guard let connection else { return false }
        return Self.valid(connection, identities: model.metadata.identities)
    }
    static func valid(_ connection: ConnectionProfile, identities: [IdentityMetadata]) -> Bool {
        !connection.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        connection.hasValidSSHEndpoints && connection.identityIDs.isSubset(of: identities.map(\.id))
    }

    enum Field { case name, host, username, identity, port, jumpHost, jumpUsername, jumpIdentity, jumpPort }

    static func hostProblem(_ input: String, jump: Bool = false) -> String? {
        let host = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ConnectionProfile.isValidSSHHost(host) else { return nil }
        let prompt = jump ? "Enter only the jump host’s hostname or IP address" : "Enter only a hostname or IP address"
        if host.contains("://") { return prompt + ", without a URL scheme." }
        if host.contains("@") { return prompt + ". Put the username in the account field." }
        if host.contains(where: \.isWhitespace) { return prompt + ", without spaces." }
        if host.hasPrefix("[") || host.hasSuffix("]") {
            return host.contains("]:") ? prompt + ", without brackets or a port." : prompt + ", without brackets."
        }
        if host.contains(":") { return prompt + ". Enter the port separately under Advanced." }
        return prompt + "."
    }

    static func problems(name: String, host: String, username: String, identityID: UUID?, port: String,
                         useJumpHost: Bool, jumpHost: String, jumpUsername: String, jumpIdentityID: UUID?,
                         jumpPort: String, identities: [IdentityMetadata], authMethod: ConnectionAuthMethod = .sshKey) -> [Field: String] {
        var result: [Field: String] = [:]
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result[.name] = "Enter a display name." }
        func endpoint(_ host: String, _ username: String, _ identity: UUID?, _ port: String, jump: Bool) {
            result[jump ? .jumpHost : .host] = hostProblem(host, jump: jump)
            if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || username.contains("\0") {
                result[jump ? .jumpUsername : .username] = jump ? "Enter the jump account username." : "Enter the account username."
            }
            if (jump || authMethod == .sshKey), !identities.contains(where: { $0.id == identity }) {
                result[jump ? .jumpIdentity : .identity] = jump ? "Choose an available key for the jump host." : "Choose an available SSH key."
            }
            if !(1...65535).contains(Int(port) ?? 0) {
                result[jump ? .jumpPort : .port] = jump ? "Enter a jump port from 1 to 65535." : "Enter an SSH port from 1 to 65535."
            }
        }
        endpoint(host, username, identityID, port, jump: false)
        if useJumpHost { endpoint(jumpHost, jumpUsername, jumpIdentityID, jumpPort, jump: true) }
        return result
    }

    static func advancedProblem(_ problems: [Field: String], expanded: Bool) -> String? {
        guard !expanded else { return nil }
        if let port = problems[.port] { return "Advanced: " + port }
        if [.jumpHost, .jumpUsername, .jumpIdentity, .jumpPort].contains(where: { problems[$0] != nil }) {
            return "Open Advanced to complete the jump host settings."
        }
        return nil
    }

    @ViewBuilder private func hint(_ message: String?) -> some View {
        if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
    }

    var body: some View {
        let problems = Self.problems(name: name, host: host, username: username, identityID: identityID, port: port,
                                    useJumpHost: useJumpHost, jumpHost: jumpHost, jumpUsername: jumpUsername,
                                    jumpIdentityID: jumpIdentityID, jumpPort: jumpPort, identities: model.metadata.identities, authMethod: authMethod)
        let showHints = edited || existing != nil || installWhenSaving
        Form {
            Section {
                TextField("Display name", text: $name).textContentType(.nickname).focused($nameFocused)
                    .accessibilityHint(showHints ? (problems[.name] ?? "") : "")
                if showHints { hint(problems[.name]) }
                TextField("Hostname or IP address", text: $host).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .accessibilityHint(showHints ? (problems[.host] ?? "") : "")
                if showHints { hint(problems[.host]) }
                TextField("Account username", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityHint(showHints ? (problems[.username] ?? "") : "")
                if showHints { hint(problems[.username]) }
                TextField("Starting directory (optional)", text: $directory).textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: { Text("Server") } footer: {
                Text("Leave the directory blank to start in the account’s home folder, or enter a full path such as /srv/files.")
            }
            Section {
                Picker("Authentication", selection: $authMethod) {
                    Text("SSH Key").tag(ConnectionAuthMethod.sshKey)
                    Text("Password").tag(ConnectionAuthMethod.password)
                    Text("Interactive (2FA)").tag(ConnectionAuthMethod.keyboardInteractive)
                }
            } footer: {
                if authMethod == .sshKey {
                    Text("If the server requires a second factor, you’ll be asked after the key is accepted.")
                } else {
                    Text(authMethod == .password
                         ? "You’ll be asked when you connect. Your account password can be reused during this foreground session and is never saved."
                         : "Answer the server’s questions when you connect. Passwords and codes entered here are never saved or reused.")
                }
            }
            if authMethod == .sshKey {
                Section("SSH identity") {
                    if model.metadata.identities.isEmpty {
                        Text("Generate a new key, or import one you already use.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Picker("Choose Existing Key", selection: $identityID) {
                            Text("Choose a key").tag(nil as UUID?)
                            ForEach(model.metadata.identities) { key in Text(key.name).tag(Optional(key.id)) }
                        }
                        .accessibilityHint(showHints ? (problems[.identity] ?? "") : "")
                    }
                    if showHints { hint(problems[.identity]) }
                    NavigationLink("Generate or Import Key", destination: KeyManagerView(model: model))
                    if !useJumpHost {
                        Toggle("Install Public Key When Saving", isOn: $installWhenSaving)
                        if installWhenSaving {
                            Text("You’ll enter the account’s password once to add the key to the server. The connection is saved after that.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                DisclosureGroup("Advanced", isExpanded: $advancedExpanded) {
                    LabeledContent("SSH port") {
                        TextField("22", text: $port).keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing).frame(maxWidth: 80).accessibilityLabel("SSH port")
                            .accessibilityHint(problems[.port] ?? "")
                    }
                    hint(problems[.port])
                    Toggle("Use Jump Host", isOn: $useJumpHost)
                    if useJumpHost {
                        TextField("Jump hostname or IP address", text: $jumpHost).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityHint(problems[.jumpHost] ?? "")
                        hint(problems[.jumpHost])
                        TextField("Jump account username", text: $jumpUsername).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityHint(problems[.jumpUsername] ?? "")
                        hint(problems[.jumpUsername])
                        LabeledContent("Jump SSH port") {
                            TextField("22", text: $jumpPort).keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing).frame(maxWidth: 80).accessibilityLabel("Jump SSH port")
                                .accessibilityHint(problems[.jumpPort] ?? "")
                        }
                        hint(problems[.jumpPort])
                        Picker("Jump Host Identity", selection: $jumpIdentityID) {
                            Text("Choose a key").tag(nil as UUID?)
                            ForEach(model.metadata.identities) { key in Text(key.name).tag(Optional(key.id)) }
                        }
                        .accessibilityHint(problems[.jumpIdentity] ?? "")
                        hint(problems[.jumpIdentity])
                        if authMethod != .sshKey {
                            NavigationLink("Generate or Import Jump Key", destination: KeyManagerView(model: model))
                        }
                        Text("Connects through another SSH server first. It must allow TCP forwarding and look up the hostname above.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if existing?.jumpHost != nil {
                            Button("Reset Trusted Jump Host Key", role: .destructive) { resetJumpTrust = true }
                        }
                    }
                    if existing != nil { Button("Reset Trusted Host Key", role: .destructive) { resetTrust = true } }
                    Toggle("Require Post-Quantum Key Exchange", isOn: $requirePostQuantum)
                    Text(requirePostQuantum
                         ? "Connects only if the server\(useJumpHost ? " and the jump host" : "") offer a post-quantum key exchange, as OpenSSH 8.5 and later do, so a recording of the connection can't be decrypted later by a quantum computer. Other servers are refused."
                         : "RemoteFiles always prefers a post-quantum key exchange and uses a classical one only when the server has none. Turn this on to refuse such servers instead.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                hint(Self.advancedProblem(problems, expanded: advancedExpanded))
            }
            Section {
                DisclosureGroup("Before you connect") {
                    Group {
                        Text("The account needs SSH access with SFTP. Browsing and searching are read-only. RemoteFiles changes files only when you ask.")
                        if authMethod == .sshKey {
                            Text(useJumpHost
                             ? "Add the key to each server from SSH Keys → Install Public Key on Server."
                             : "To set up the key, turn on Install Public Key When Saving, or add the public key to the account’s ~/.ssh/authorized_keys yourself.")
                        }
                        Text("Using Tailscale? Enter the server’s MagicDNS name or Tailscale IP address.")
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: [name, host, username, directory, port]) { edited = true }
        .onChange(of: nameFocused) { if !nameFocused { edited = true } }
        .onChange(of: authMethod) { installWhenSaving = false }
        .onChange(of: identityID) { previous, _ in if previous != nil { edited = true } }
        .navigationTitle(existing == nil ? "Add Connection" : "Edit Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let value = connection, valid else { return }
                    if value.authMethod == .sshKey && installWhenSaving && !useJumpHost,
                       let identity = model.metadata.identities.first(where: { $0.id == value.identityID }) {
                        installation = ConnectionKeySetup(profile: value, identity: identity)
                    } else {
                        save(value)
                    }
                }.disabled(!valid || saving)
            }
        }
        .sheet(item: $installation, onDismiss: {
            if let profile = pendingInstallSave {
                pendingInstallSave = nil
                save(profile)
            }
        }) { setup in
            NavigationStack {
                PublicKeyInstallationView(model: model, identity: setup.identity, connection: setup.profile) {
                    pendingInstallSave = setup.profile
                    installation = nil
                }
            }
        }
        .onAppear {
            if !initialized, let existing {
                authMethod = existing.authMethod
                name = existing.name; host = existing.host; username = existing.username
                if let jump = existing.jumpHost {
                    useJumpHost = true; jumpHost = jump.host; jumpPort = String(jump.port)
                    jumpUsername = jump.username; jumpIdentityID = jump.identityID
                }
                port = String(existing.port); directory = existing.startingDirectory; tailscale = existing.usesTailscale; identityID = existing.identityID
                requirePostQuantum = existing.requiresPostQuantumKeyExchange
                // Anything set here shouldn't be hidden from whoever is editing it.
                advancedExpanded = existing.port != 22 || existing.jumpHost != nil || existing.requiresPostQuantumKeyExchange
            }
            initialized = true
            if identityID == nil { identityID = model.metadata.identities.first?.id }
            if jumpIdentityID == nil { jumpIdentityID = identityID }
        }
        .confirmationDialog("Forget this jump host’s trusted key?", isPresented: $resetJumpTrust, titleVisibility: .visible) {
            Button("Reset Jump Host Trust", role: .destructive) {
                guard let existing else { return }
                Task { await model.resetJumpHostTrust(for: existing) }
            }
        } message: {
            if let jump = existing?.jumpHost {
                Text("The next connection through \(jump.host):\(String(jump.port)) will require you to verify the jump host fingerprint again.")
            }
        }

        .confirmationDialog("Forget this host’s trusted key?", isPresented: $resetTrust, titleVisibility: .visible) {
            Button("Reset Host Trust", role: .destructive) {
                guard let existing else { return }
                Task { await model.resetTrust(for: existing) }
            }
        } message: {
            if let existing {
                Text("The next connection to \(existing.host):\(String(existing.port)) will require you to verify the server fingerprint again.")
            }
        }
    }

    private func save(_ value: ConnectionProfile) {
        saving = true
        Task {
            let saved = await Self.save(value, in: model)
            saving = false
            if saved { dismiss() }
        }
    }

    static func save(_ value: ConnectionProfile, in model: AppModel) async -> Bool {
        // The key may have gone away while the installation sheet was up.
        guard valid(value, identities: model.metadata.identities) else {
            model.errorMessage = "Choose an available SSH key for each server."
            return false
        }
        model.errorMessage = nil
        return await model.saveConnection(value)
    }
}
#endif
