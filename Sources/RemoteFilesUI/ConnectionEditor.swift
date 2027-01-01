#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// Owned by the editor throughout navigation to SSH Keys and any verification sheets.
struct ConnectionDraft: Equatable {
    var id = UUID()
    var name = "", host = "", username = "", port = "22", directory = ""
    var authMethod = ConnectionAuthMethod.sshKey
    var identityID: UUID?
    var useJumpHost = false, jumpHost = "", jumpPort = "22", jumpUsername = ""
    var jumpIdentityID: UUID?
    var requirePostQuantum = false
    private var tailscale = false

    init(existing: ConnectionProfile? = nil, defaultIdentity: UUID? = nil) {
        identityID = existing?.identityID ?? defaultIdentity
        jumpIdentityID = existing?.jumpHost?.identityID ?? identityID
        guard let existing else { return }
        authMethod = existing.authMethod
        id = existing.id
        name = existing.name; host = existing.host; username = existing.username
        port = String(existing.port); directory = existing.startingDirectory
        tailscale = existing.usesTailscale
        requirePostQuantum = existing.requiresPostQuantumKeyExchange
        if let jump = existing.jumpHost {
            useJumpHost = true; jumpHost = jump.host; jumpPort = String(jump.port); jumpUsername = jump.username
        }
    }

    mutating func createdKey(_ key: IdentityMetadata) {
        guard identityID == nil else { return }
        identityID = key.id
        if jumpIdentityID == nil { jumpIdentityID = key.id }
    }

    static func directoryProblem(_ input: String) -> String? {
        if RemotePath.hasControlCharacter(input) || input.unicodeScalars.contains(where: { (0x80...0x9F).contains($0.value) }) {
            return "Remove control characters from the starting directory."
        }
        let path = input.trimmingCharacters(in: .whitespaces)
        guard path.utf8.first == 0x7E else { return nil }
        // Match the transport's byte-wise component checks, including slashes next to combining marks.
        let names = RemotePath.components(of: path)
        guard names.first == "~" else { return "Leave the directory blank for home, or enter a full path such as /srv/files." }
        if RemotePath.hasDoubledSeparator(path) || names.dropFirst().contains(where: RemotePath.isDotName) {
            return "Remove doubled slashes and any . or .. components from the path."
        }
        return nil
    }

    var connection: ConnectionProfile? {
        guard authMethod != .sshKey || identityID != nil, let targetPort = Int(port), Self.directoryProblem(directory) == nil else { return nil }
        let hop: JumpHost?
        if useJumpHost {
            guard let jumpIdentityID, let hopPort = Int(jumpPort) else { return nil }
            hop = JumpHost(host: jumpHost.trimmingCharacters(in: .whitespacesAndNewlines), port: hopPort,
                           username: jumpUsername.trimmingCharacters(in: .whitespacesAndNewlines), identityID: jumpIdentityID)
        } else { hop = nil }
        var profile = ConnectionProfile(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                 host: host.trimmingCharacters(in: .whitespacesAndNewlines), port: targetPort,
                                 username: username.trimmingCharacters(in: .whitespacesAndNewlines), identityID: identityID,
                                 authMethod: authMethod, usesTailscale: tailscale, jumpHost: hop,
                                 requiresPostQuantumKeyExchange: requirePostQuantum)
        // The initializer turns blank into ".". Keep the draft spelling for both Test and Save.
        // Only the remote SFTP server can resolve the account's home directory.
        profile.startingDirectory = directory.trimmingCharacters(in: .whitespaces)
        return profile
    }
}

struct ConnectionEditor: View {
    @Bindable var model: AppModel
    let existing: ConnectionProfile?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft: ConnectionDraft
    @State private var test: ConnectionTest?
    @State private var edited = false
    @FocusState private var nameFocused: Bool
    @State private var resetTrust = false
    @State private var saving = false
    @State private var resetJumpTrust = false
    @State private var installWhenSaving = false
    @State private var installation: ConnectionKeySetup?
    @State private var pendingInstallSave: ConnectionProfile?
    @State private var advancedExpanded: Bool
    @ScaledMetric private var portWidth = 80.0

    init(model: AppModel, existing: ConnectionProfile?) {
        self.model = model
        self.existing = existing
        let draft = ConnectionDraft(existing: existing, defaultIdentity: model.metadata.identities.first?.id)
        _draft = State(initialValue: draft)
        _advancedExpanded = State(initialValue: draft.port != "22" || draft.useJumpHost || draft.requirePostQuantum)
    }

    private struct ConnectionKeySetup: Identifiable {
        let profile: ConnectionProfile
        let identity: IdentityMetadata
        var id: UUID { profile.id }
    }
    private var connection: ConnectionProfile? { draft.connection }
    private var testing: Bool { test?.running == true }

    private var valid: Bool {
        guard let connection else { return false }
        return Self.valid(connection, identities: model.metadata.identities)
    }
    static func valid(_ connection: ConnectionProfile, identities: [IdentityMetadata]) -> Bool {
        !connection.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        ConnectionDraft.directoryProblem(connection.startingDirectory) == nil && connection.hasValidSSHEndpoints &&
        connection.identityIDs.isSubset(of: identities.map(\.id))
    }

    enum Field { case name, host, username, directory, identity, port, jumpHost, jumpUsername, jumpIdentity, jumpPort }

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
                         jumpPort: String, identities: [IdentityMetadata], directory: String = "",
                         authMethod: ConnectionAuthMethod = .sshKey) -> [Field: String] {
        var result: [Field: String] = [:]
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result[.name] = "Enter a display name." }
        result[.directory] = ConnectionDraft.directoryProblem(directory)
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
        let problems = Self.problems(name: draft.name, host: draft.host, username: draft.username, identityID: draft.identityID, port: draft.port,
                                    useJumpHost: draft.useJumpHost, jumpHost: draft.jumpHost, jumpUsername: draft.jumpUsername,
                                    jumpIdentityID: draft.jumpIdentityID, jumpPort: draft.jumpPort, identities: model.metadata.identities,
                                    directory: draft.directory, authMethod: draft.authMethod)
        let showHints = edited || existing != nil || installWhenSaving
        Form {
            Section {
                TextField("Display name", text: $draft.name).textContentType(.nickname).focused($nameFocused)
                    .accessibilityHint(showHints ? (problems[.name] ?? "") : "")
                if showHints { hint(problems[.name]) }
                TextField("Hostname or IP address", text: $draft.host).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .accessibilityHint(showHints ? (problems[.host] ?? "") : "")
                if showHints { hint(problems[.host]) }
                TextField("Account username", text: $draft.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityHint(showHints ? (problems[.username] ?? "") : "")
                if showHints { hint(problems[.username]) }
                TextField("Starting directory (optional)", text: $draft.directory).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityHint(problems[.directory] ?? "")
                hint(problems[.directory])
            } header: { Text("Server") } footer: {
                Text("Leave the directory blank to start in the account’s home folder, or enter a full path such as /srv/files.")
            }
            .disabled(testing)
            Section {
                Picker("Authentication", selection: $draft.authMethod) {
                    Text("SSH Key").tag(ConnectionAuthMethod.sshKey)
                    Text("Password").tag(ConnectionAuthMethod.password)
                    Text("Interactive (2FA)").tag(ConnectionAuthMethod.keyboardInteractive)
                }
            } footer: {
                switch draft.authMethod {
                case .sshKey:
                    Text("If the server requires a second factor, you’ll be asked after the key is accepted.")
                case .password:
                    Text("Your account password is never saved. Browsing can reuse it during this foreground session. Test Connection asks separately.")
                case .keyboardInteractive:
                    Text("Answer the server’s questions when you connect. Passwords and codes entered here are never saved or reused.")
                }
            }
            .disabled(testing)
            if draft.authMethod == .sshKey {
                Section("SSH identity") {
                    if model.metadata.identities.isEmpty {
                        Text("Generate a new key, or import one you already use.").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Picker("Choose Existing Key", selection: $draft.identityID) {
                            Text("Choose a key").tag(nil as UUID?)
                            ForEach(model.metadata.identities) { key in Text(key.name).tag(Optional(key.id)) }
                        }
                        .accessibilityHint(showHints ? (problems[.identity] ?? "") : "")
                    }
                    if showHints { hint(problems[.identity]) }
                    NavigationLink("Generate or Import Key") {
                        KeyManagerView(model: model) { draft.createdKey($0) }
                    }
                    if !draft.useJumpHost {
                        Toggle("Install Public Key When Saving", isOn: $installWhenSaving)
                        if installWhenSaving {
                            Text("You’ll enter the account’s password once to add the key to the server. The connection is saved after that.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(testing)
            }
            Section {
                DisclosureGroup("Advanced", isExpanded: $advancedExpanded) {
                    LabeledContent("SSH port") {
                        TextField("22", text: $draft.port).keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing).frame(maxWidth: portWidth).accessibilityLabel("SSH port")
                            .accessibilityHint(problems[.port] ?? "")
                    }
                    hint(problems[.port])
                    Toggle("Use Jump Host", isOn: $draft.useJumpHost)
                    if draft.useJumpHost {
                        TextField("Jump hostname or IP address", text: $draft.jumpHost).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityHint(problems[.jumpHost] ?? "")
                        hint(problems[.jumpHost])
                        TextField("Jump account username", text: $draft.jumpUsername).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityHint(problems[.jumpUsername] ?? "")
                        hint(problems[.jumpUsername])
                        LabeledContent("Jump SSH port") {
                            TextField("22", text: $draft.jumpPort).keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing).frame(maxWidth: portWidth).accessibilityLabel("Jump SSH port")
                                .accessibilityHint(problems[.jumpPort] ?? "")
                        }
                        hint(problems[.jumpPort])
                        Picker("Jump Host Identity", selection: $draft.jumpIdentityID) {
                            Text("Choose a key").tag(nil as UUID?)
                            ForEach(model.metadata.identities) { key in Text(key.name).tag(Optional(key.id)) }
                        }
                        .accessibilityHint(problems[.jumpIdentity] ?? "")
                        hint(problems[.jumpIdentity])
                        if draft.authMethod != .sshKey {
                            NavigationLink("Generate or Import Jump Key") {
                                KeyManagerView(model: model) { draft.jumpIdentityID = $0.id }
                            }
                        }
                        Text("Connects through another SSH server first. It must allow TCP forwarding and look up the hostname above.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if existing?.jumpHost != nil {
                            Button("Reset Trusted Jump Host Key", role: .destructive) { resetJumpTrust = true }
                        }
                    }
                    if existing != nil { Button("Reset Trusted Host Key", role: .destructive) { resetTrust = true } }
                    Toggle("Require Post-Quantum Key Exchange", isOn: $draft.requirePostQuantum)
                    Text(draft.requirePostQuantum
                         ? "Connects only if the server\(draft.useJumpHost ? " and the jump host" : "") offer a post-quantum key exchange, as OpenSSH 8.5 and later do, so a recording of the connection can't be decrypted later by a quantum computer. Other servers are refused."
                         : "RemoteFiles always prefers a post-quantum key exchange and uses a classical one only when the server has none. Turn this on to refuse such servers instead.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                hint(Self.advancedProblem(problems, expanded: advancedExpanded))
            }
            .disabled(testing)
            testSection
            Section {
                DisclosureGroup("Before you connect") {
                    Group {
                        Text("The account needs SSH access with SFTP. Browsing and searching are read-only. RemoteFiles changes files only when you ask.")
                        if draft.authMethod == .sshKey {
                            Text(draft.useJumpHost
                                 ? "Add the key to each server from SSH Keys → Install Public Key on Server."
                                 : "To set up the key, turn on Install Public Key When Saving, or add the public key to the account’s ~/.ssh/authorized_keys yourself.")
                        }
                        Text("Using Tailscale? Enter the server’s MagicDNS name or Tailscale IP address.")
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: [draft.name, draft.host, draft.username, draft.directory, draft.port]) { edited = true }
        .onChange(of: nameFocused) { if !nameFocused { edited = true } }
        .onChange(of: draft.authMethod) { installWhenSaving = false }
        .onChange(of: draft.identityID) { previous, _ in if previous != nil { edited = true } }
        .navigationTitle(existing == nil ? "Add Connection" : "Edit Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancelTest(); dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let value = connection, valid, !saving, !testing else { return }
                    if value.authMethod == .sshKey && installWhenSaving && !draft.useJumpHost,
                       let identity = model.metadata.identities.first(where: { $0.id == value.identityID }) {
                        installation = ConnectionKeySetup(profile: value, identity: identity)
                    } else {
                        save(value)
                    }
                }.disabled(!valid || saving || testing)
            }
        }
        .sheet(item: Binding(get: { test?.prompt }, set: { test?.prompt = $0 }),
               onDismiss: { test?.promptDismissed() }) { prompt in
            if let test { ConnectionTestPrompt(model: model, test: test, prompt: prompt) }
        }
        .signInSheet(test?.signIn)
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
            .coversKeyboardCommands()
        }
        .onChange(of: draft) { cancelTest() }
        .onChange(of: scenePhase) { if scenePhase == .background { cancelTest() } }
        .onDisappear { if test?.prompt == nil, test?.signIn.request == nil { cancelTest() } }
        .confirmationDialog("Forget this jump host’s trusted key?", isPresented: $resetJumpTrust, titleVisibility: .visible) {
            Button("Reset Jump Host Trust", role: .destructive) {
                guard let existing else { return }
                cancelTest()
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
                cancelTest()
                Task { await model.resetTrust(for: existing) }
            }
        } message: {
            if let existing {
                Text("The next connection to \(existing.host):\(String(existing.port)) will require you to verify the server fingerprint again.")
            }
        }
    }

    private var testSection: some View {
        Section {
            if testing {
                HStack {
                    ProgressView().accessibilityHidden(true)
                    Text("Testing connection…")
                }
                Button("Cancel Test", role: .cancel) { cancelTest() }
                    .keyboardShortcut(".", modifiers: .command)
            } else {
                Button("Test Connection") {
                    guard let connection, valid, !saving, !testing else { return }
                    let attempt = ConnectionTest(profile: connection, model: model)
                    test = attempt
                    attempt.start()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!valid || saving)
            }
            if let test { ConnectionTestStatus(test: test).id(ObjectIdentifier(test)) }
        } footer: {
            Text("Testing is optional. You can save now and verify the host when you connect.")
        }
    }

    private func cancelTest() {
        test?.cancel()
        test = nil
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
        if let problem = ConnectionDraft.directoryProblem(value.startingDirectory) {
            model.errorMessage = problem
            return false
        }
        // The key may have gone away while the installation sheet was up.
        guard valid(value, identities: model.metadata.identities) else {
            model.errorMessage = "Choose an available SSH key for each server."
            return false
        }
        model.errorMessage = nil
        return await model.saveConnection(value)
    }
}

struct ConnectionTestPrompt: View {
    let model: AppModel
    let test: ConnectionTest
    let prompt: AppModel.Sheet

    var body: some View {
        NavigationStack {
            switch prompt {
            case .trust(let endpoint, let key):
                TrustView(model: model, endpoint: endpoint, key: key, connectionTest: test)
            case .changed(let endpoint, let previous, let current):
                ChangedHostView(model: model, endpoint: endpoint, previous: previous, current: current, connectionTest: test)
            case .unlock(let identity):
                UnlockKeyView(model: model, identity: identity, connectionTest: test)
            default: EmptyView()
            }
        }
        .coversKeyboardCommands()
    }
}

/// One test owns its transport and its in-memory unlocks, even when editing a connected profile.
/// Only an explicit decision in the host sheets changes the shared trust store.
@MainActor @Observable final class ConnectionTest {
    typealias Service = RemoteFileService & KeyExchangeReporting & RemoteFileSessionClosing
    let profile: ConnectionProfile
    let identities: IdentityStore
    let signIn: SSHSignInCoordinator
    private let service: any Service
    private(set) var operation: Task<Void, Never>?
    private(set) var running = false
    private(set) var success: (path: String, count: Int, exchange: ConnectionKeyExchange?)?
    private(set) var failure: Failure?
    var prompt: AppModel.Sheet?
    private var retryAfterDismissal = false

    init(profile: ConnectionProfile, model: AppModel, identities: IdentityStore = IdentityStore(),
         service: (any Service)? = nil) {
        self.profile = profile
        self.identities = identities
        let signIn = SSHSignInCoordinator()
        self.signIn = signIn
        self.service = service ?? SFTPRemoteFileService(identityStore: identities, trustStore: model.trust,
                                                        metadataStore: model.metadataStore, credentials: signIn.makeCredentials())
    }

    func start() {
        signIn.foreground = true
        running = true
        operation = Task {
            do {
                try Task.checkCancellation()
                let listing = try await service.listDirectory(profile: profile, path: profile.startingDirectory)
                try Task.checkCancellation()
                let exchange = await service.keyExchange(of: profile.id)
                await service.disconnect()
                guard !Task.isCancelled else { return }
                success = (listing.path, listing.entries.count, exchange)
            } catch {
                guard !Task.isCancelled else { return }
                if let challenge = Self.challenge(for: error) {
                    // The next hop may still need the first hop's unlocked key.
                    await service.closeSessionPreservingUnlockedIdentities()
                    guard !Task.isCancelled else { return }
                    prompt = challenge
                    return
                }
                await service.disconnect()
                guard !Task.isCancelled else { return }
                if !(error is CancellationError) { failure = Failure(error, profile: profile) }
            }
            signIn.foreground = false
            signIn.cancel()
            running = false
        }
    }

    private static func challenge(for error: Error) -> AppModel.Sheet? {
        switch error {
        case HostTrustError.unknown(let endpoint, let key): .trust(endpoint, key)
        case HostTrustError.changed(let endpoint, let previous, let current): .changed(endpoint, previous, current)
        case let locked as ConnectionIdentityUnlockRequired: .unlock(locked.identity)
        default: nil
        }
    }

    func resolvedPrompt() {
        guard running, prompt != nil else { return }
        retryAfterDismissal = true
        prompt = nil
    }

    func promptDismissed() {
        guard running else { return }
        if retryAfterDismissal {
            retryAfterDismissal = false
            start()
        } else { cancel() }
    }

    func cancel() {
        guard running else { return }
        operation?.cancel()
        signIn.foreground = false
        signIn.cancel()
        running = false
        prompt = nil
        // Don't wait for a blocked listing or system prompt to cooperate with cancellation.
        operation = Task { await service.disconnect() }
    }

    struct Failure {
        let message: String
        let diagnostics: String

        init(_ error: Error, profile: ConnectionProfile) {
            // Never copy server-supplied text, account names, paths, key material or raw errors.
            let reason: String
            switch error {
            case RemoteFileError.authenticationFailed: reason = "SSH authentication failed"
            case is IdentityError, is ConnectionIdentityUnlockRequired: reason = "SSH key unavailable"
            case RemoteFileError.permissionDenied: reason = "Starting directory access denied"
            case RemoteFileError.notFound: reason = "Starting directory not found"
            case RemoteFileError.invalidPath: reason = "Invalid starting directory"
            case RemoteFileError.listingTooLarge: reason = "Starting directory too large"
            case RemoteFileError.securityFailure, is HostTrustError: reason = "SSH verification failed"
            case RemoteFileError.timedOut: reason = "Network timeout"
            case _ where SFTPRemoteFileService.isTransportFailure(error): reason = "Network connection failed"
            default: reason = "SFTP request failed"
            }
            let detail = error.localizedDescription
            message = detail.hasPrefix(reason) ? detail : reason + ". " + detail
            let jump = profile.jumpHost == nil ? "none" : "[redacted]"
            let directory = ["", ".", "./", "~", "~/"].contains(profile.startingDirectory) ? "home" : "[redacted]"
            diagnostics = """
            RemoteFiles connection test
            Host: [redacted]
            Port: \(profile.port == 22 ? "default" : "custom")
            Jump host: \(jump)
            Starting directory: \(directory)
            Error: \(reason)
            """
        }

        @MainActor func copyDiagnostics(to clipboard: UIPasteboard = .general, now: Date = Date()) {
            SourceClipboard.copy(diagnostics, to: clipboard, now: now)
        }
    }
}

private struct ConnectionTestStatus: View {
    let test: ConnectionTest
    @State private var copied = false
    @AccessibilityFocusState private var statusFocused: Bool

    var body: some View {
        if let success = test.success {
            Label {
                Text("Connected to \(test.profile.host) · Listed \(success.path) (\(success.count) \(success.count == 1 ? "item" : "items"))")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            .accessibilityFocused($statusFocused)
            .onAppear { statusFocused = true }
            if let exchange = success.exchange {
                let mixed = exchange.jumpHost.map { KeyExchangeAlgorithm.isPostQuantum($0) != KeyExchangeAlgorithm.isPostQuantum(exchange.destination) } ?? false
                Label(mixed ? "Post-quantum and classical key exchange" : exchange.isPostQuantum ? "Post-quantum key exchange" : "Classical key exchange",
                      systemImage: exchange.isPostQuantum ? "lock.shield.fill" : "lock.fill")
                    .font(.subheadline)
            }
        } else if let failure = test.failure {
            Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                .accessibilityFocused($statusFocused)
                .onAppear { statusFocused = true }
            Button(copied ? "Diagnostics Copied" : "Copy Diagnostics", systemImage: "doc.on.doc") {
                failure.copyDiagnostics()
                copied = true
            }
        }
    }
}
#endif
