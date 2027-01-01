#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import LocalAuthentication
import RemoteFilesCore

struct KeyManagerView: View {
    let model: AppModel
    var onCreated: ((IdentityMetadata) -> Void)? = nil
    @State private var creation: KeyCreationMode?
    @State private var createdIdentity: IdentityMetadata?
    @State private var selectedIdentity: IdentityMetadata?

    var body: some View {
        List {
            Section {
                Button { creation = .generate } label: { Label("Generate Key", systemImage: "key.fill") }.disabled(model.demo)
                Button { creation = .importKey } label: { Label("Import Key", systemImage: "square.and.arrow.down") }.disabled(model.demo)
            } footer: {
                Text(model.demo ? "Leave Demo to create or import an SSH identity." : "Generate a new key for RemoteFiles, or import an OpenSSH Ed25519, RSA or ECDSA key you already use.")
            }
            Section("Saved identities") {
                if model.metadata.identities.isEmpty {
                    ContentUnavailableView("No SSH identities", systemImage: "key", description: Text("Generate a key to get started."))
                }
                ForEach(model.metadata.identities) { identity in
                    NavigationLink {
                        IdentityDetailsView(model: model, identity: identity)
                    } label: {
                        LocationRow(name: identity.name,
                                    subtitle: "\(identity.algorithmName) · \(identity.protectionSummary)",
                                    symbol: "key")
                    }
                }
            }
        }
        .navigationTitle("SSH Keys")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $creation, onDismiss: {
            if let createdIdentity { selectedIdentity = createdIdentity; self.createdIdentity = nil }
        }) { mode in
            NavigationStack {
                KeyCreationView(model: model, mode: mode) { identity in
                    createdIdentity = identity
                    onCreated?(identity)
                }
            }
        }
        .navigationDestination(item: $selectedIdentity) { IdentityDetailsView(model: model, identity: $0) }
    }
}

private struct IdentityDetailsView: View {
    let model: AppModel
    let identity: IdentityMetadata
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var confirmDeletion = false
    @State private var showInstallation = false
    @State private var showExport = false
    @State private var biometricUnlock = false
    @State private var biometricMessage: String?
    private var connections: [ConnectionProfile] { model.metadata.connections.filter { $0.identityIDs.contains(identity.id) } }
    private var biometryName: String { BiometricUnlock.deviceName ?? "Face ID" }

    var body: some View {
        Form {
            Section {
                LabeledContent("Algorithm", value: identity.algorithmName)
                FingerprintView(value: identity.fingerprint)
                PublicKeyText(value: identity.publicKey)
                Button {
                    UIPasteboard.general.string = identity.publicKey
                    copied = true
                } label: { Label(copied ? "Public Key Copied" : "Copy Public Key", systemImage: copied ? "checkmark" : "doc.on.doc") }
                ShareLink(item: identity.publicKey) { Label("Share Public Key", systemImage: "square.and.arrow.up") }
                Button("Install Public Key on Server", systemImage: "server.rack") { showInstallation = true }.disabled(model.demo)
            } header: { Text("Public identity") } footer: {
                Text("Add this public key to the server account's ~/.ssh/authorized_keys file. "
                     + (identity.isHardwareBacked ? "The private key stays in this device's Secure Enclave." : "The private key remains in this device's Keychain."))
            }
            if let secureEnclave = identity.secureEnclave {
                Section {
                    LabeledContent("Stored in", value: "Secure Enclave")
                    LabeledContent("Before use", value: secureEnclave.requiresUserPresence ? "Ask for \(BiometricUnlock.name ?? "Passcode")" : "Device unlocked")
                } header: { Text("Protection") } footer: {
                    Text("This key was created in this device's Secure Enclave and can't be exported, copied or backed up. "
                         + "If this device is lost, replaced or erased, generate a new key and add it to your servers."
                         + (secureEnclave.requiresUserPresence ? " \(BiometricUnlock.orPasscode) is asked for before the key is first used after RemoteFiles returns to the foreground." : ""))
                }
            }
            if identity.requiresPassphrase, biometricUnlock || BiometricUnlock.name != nil {
                Section {
                    LabeledContent("\(biometryName) Unlock", value: biometricUnlock ? "On" : "Off")
                    if biometricUnlock {
                        Button("Turn Off \(biometryName) Unlock", role: .destructive) { turnOffBiometricUnlock() }
                    }
                    if let biometricMessage { Text(biometricMessage).foregroundStyle(.red) }
                } header: { Text("Unlock") } footer: {
                    Text(biometricUnlock
                         ? "An unlocked copy of this key is kept in this device's Keychain, readable only with \(biometryName) as enrolled when it was turned on. Turning it off deletes that copy; the passphrase still unlocks the key."
                         : "To turn it on, unlock this key with its passphrase when connecting and choose “Use \(biometryName) next time”.")
                }
            }
            if !connections.isEmpty {
                Section {
                    ForEach(connections) { connection in Text(connection.name) }
                } header: { Text("Used by") } footer: {
                    Text("Choose another identity for these connections before deleting this key.")
                }
            }
            if !identity.isHardwareBacked {
                Section {
                    Button("Export Private Key", systemImage: "square.and.arrow.up") { showExport = true }
                        .disabled(model.demo)
                } footer: {
                    Text("Save a copy to Files for backup or use on another device. Anyone with an unencrypted private key can use this identity.")
                }
            }
            Section {
                Button("Delete Identity", role: .destructive) { confirmDeletion = true }.disabled(!connections.isEmpty)
            }
        }
        .navigationTitle(identity.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showInstallation) {
            NavigationStack { PublicKeyInstallationView(model: model, identity: identity, connection: model.installationConnection(for: identity)) }
        }
        .sheet(isPresented: $showExport) {
            NavigationStack { PrivateKeyExportView(identities: model.identities, identity: identity) }
        }
        .task { biometricUnlock = await model.identities.hasBiometricUnlock(identity) }
        .confirmationDialog("Delete this SSH identity from this device?", isPresented: $confirmDeletion, titleVisibility: .visible) {
            Button("Delete Identity", role: .destructive) {
                Task {
                    await model.deleteIdentity(identity)
                    if !model.metadata.identities.contains(where: { $0.id == identity.id }) { dismiss() }
                }
            }
        }
    }
}

private extension IdentityDetailsView {
    func turnOffBiometricUnlock() {
        biometricMessage = nil
        Task {
            do { try await model.identities.disableBiometricUnlock(identity) }
            catch { biometricMessage = error.localizedDescription }
            biometricUnlock = await model.identities.hasBiometricUnlock(identity)
        }
    }
}

private enum KeyCreationMode: String, Identifiable {
    case generate, importKey
    var id: String { rawValue }
    var title: String { self == .generate ? "Generate Key" : "Import Key" }
}

private struct KeyCreationView: View {
    let model: AppModel
    let mode: KeyCreationMode
    let onCreated: (IdentityMetadata) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var name = ""
    @State private var privateText = ""
    @State private var passphrase = ""
    @State private var selectedSource: String?
    @State private var showImporter = false
    @State private var isWorking = false
    @State private var message: String?
    @State private var operation: Task<Void, Never>?
    @State private var secureEnclave = false
    @State private var requireUserPresence = true

    var body: some View {
        Form {
            Section {
                TextField("Identity name", text: $name).textContentType(.nickname)
            } footer: {
                Text("A name helps you choose the right identity when adding a connection.")
            }
            if mode == .importKey {
                Section {
                    Button { showImporter = true } label: { Label("Choose Key File", systemImage: "folder") }
                    PasteButton(payloadType: String.self) { values in
                        if let value = values.first { pasteKey(value) }
                    }.accessibilityLabel("Paste Private Key")
                    if let source = selectedSource {
                        Label(source, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    SecureField("Passphrase, if encrypted", text: $passphrase)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                } header: { Text("OpenSSH private key") } footer: {
                    Text("Choose the private-key file, including extensionless files. Its passphrase is used only to unlock the key. Encrypted keys stay encrypted in Keychain.")
                }
            } else if model.identities.canGenerateSecureEnclaveKeys {
                Section {
                    Picker("Key type", selection: $secureEnclave) {
                        Text("Ed25519").tag(false)
                        Text("Secure Enclave").tag(true)
                    }
                    if secureEnclave {
                        Toggle("Ask for \(BiometricUnlock.name ?? "Passcode") Before Use", isOn: $requireUserPresence)
                    }
                } footer: {
                    Text(secureEnclave
                         ? "An ECDSA P-256 key is created in this device's Secure Enclave. It can't be exported or backed up, so if this device is lost or erased you'll need a new key. "
                            + (requireUserPresence ? "\(BiometricUnlock.orPasscode) is asked for before the key is first used after RemoteFiles returns to the foreground. " : "")
                            + "After creating it, copy or share its public key to authorise access on the server."
                         : "The private key is generated on this device and kept in Keychain, from where you can export it. After creating it, copy or share its public key to authorise access on the server.")
                }
            } else {
                Section {
                    Label("Ed25519", systemImage: "key.fill")
                    Text("The private key is generated on this device and kept in Keychain. After creating it, copy or share its public key to authorise access on the server.")
                        .foregroundStyle(.secondary)
                }
            }
            if let message { Section { Text(message).foregroundStyle(.red).accessibilityLabel("Error: \(message)") } }
            Section {
                Button(action: save) {
                    HStack {
                        Text(mode == .generate ? "Generate Key" : "Validate & Import")
                        Spacer()
                        if isWorking { ProgressView() }
                    }
                }.disabled(isWorking || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (mode == .importKey && privateText.isEmpty))
            }
        }
        .disabled(isWorking)
        .navigationTitle(mode.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item, .data], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { readFile(url) }
            case .failure(let error): message = error.localizedDescription
            }
        }
        .onDisappear { clearSecrets(); operation?.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { cancel() } }
    }

    private func pasteKey(_ value: String) {
        // The native paste control supplies text only after an explicit user action.
        guard !value.isEmpty else {
            message = "The clipboard does not contain text."; return
        }
        guard value.utf8.count <= 256 * 1024 else {
            message = "This key is too large. Choose a private-key file below 256 KiB."; return
        }
        privateText = value
        selectedSource = "Private key pasted"
        message = nil
    }

    private func readFile(_ url: URL) {
        isWorking = true; message = nil
        operation = Task {
            do {
                let text = try await Task.detached(priority: .userInitiated) { try PrivateKeyFile.readText(url) }.value
                try Task.checkCancellation()
                privateText = text; selectedSource = url.lastPathComponent
                if name.isEmpty { name = url.lastPathComponent }
            } catch is CancellationError { }
            catch { message = error.localizedDescription }
            isWorking = false
        }
    }

    private func save() {
        guard !model.demo else { message = "Leave Demo to create or import an SSH identity."; return }
        isWorking = true; message = nil
        operation = Task {
            do {
                let identity: IdentityMetadata
                if mode == .generate, secureEnclave {
                    identity = try await model.identities.generateSecureEnclaveKey(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                                                                   requiringUserPresence: requireUserPresence)
                } else if mode == .generate {
                    identity = try await model.identities.generate(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    identity = try await model.identities.importKey(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                  openSSH: privateText, passphrase: passphrase.isEmpty ? nil : passphrase)
                }
                do {
                    try Task.checkCancellation()
                    try await model.addIdentity(identity)
                } catch {
                    // Metadata must be saved successfully before the new identity is considered usable.
                    try? await model.identities.delete(identity, referencedBy: [])
                    throw error
                }
                clearSecrets(); onCreated(identity); dismiss()
            } catch is CancellationError { clearSecrets() }
            catch { passphrase = ""; message = error.localizedDescription }
            isWorking = false
        }
    }

    private func clearSecrets() { privateText = ""; passphrase = ""; selectedSource = nil }
    private func cancel() { operation?.cancel(); clearSecrets(); dismiss() }
}

struct TrustView: View {
    let model: AppModel
    let endpoint: HostEndpoint
    let key: HostKeyDetails
    var connectionTest: ConnectionTest? = nil
    @State private var message: String?
    @State private var isWorking = false

    var body: some View {
        Form {
            Section("Server") {
                LabeledContent("Host", value: endpoint.host)
                LabeledContent("Port", value: String(endpoint.port))
                if let via = endpoint.via { LabeledContent("Through Jump Host", value: "\(via.host):\(via.port)") }
                LabeledContent("Algorithm", value: key.algorithm)
            }
            Section { FingerprintView(value: key.fingerprint) } header: { Text("Host fingerprint") } footer: {
                Text("Compare this fingerprint with one obtained directly from the server or its administrator. Trust it only when they match.")
            }
            if let message { Section { Text(message).foregroundStyle(.red) } }
            Section {
                Button("Trust & Connect") {
                    isWorking = true
                    Task {
                        do {
                            try await model.trust.trustUnknown(endpoint: endpoint, key: key)
                            if let connectionTest { connectionTest.resolvedPrompt() }
                            else { model.sheet = nil; model.sessionRevision += 1 }
                        } catch { message = error.localizedDescription }
                        isWorking = false
                    }
                }.disabled(isWorking)
            }
        }
        .navigationTitle("Verify Host Key")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    if let connectionTest { connectionTest.cancel() } else { model.sheet = nil }
                }
            }
        }
    }
}

struct ChangedHostView: View {
    let model: AppModel
    let endpoint: HostEndpoint
    let previous: HostKeyDetails
    let current: HostKeyDetails
    var connectionTest: ConnectionTest? = nil
    @State private var showReset = false
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Label("Connection Blocked", systemImage: "exclamationmark.shield.fill").foregroundStyle(.red)
                Text("The host key for \(endpoint.displayName) differs from the saved key. Verify the change directly with the server or its administrator before resetting trust.")
            }
            Section("Previously trusted · \(previous.algorithm)") { FingerprintView(value: previous.fingerprint) }
            Section("Presented now · \(current.algorithm)") { FingerprintView(value: current.fingerprint) }
            if let message { Section { Text(message).foregroundStyle(.red) } }
            Section {
                Button("Reset Saved Trust", role: .destructive) { showReset = true }
            } footer: {
                Text("Resetting removes the saved key. You must verify and accept the host key again before connecting.")
            }
        }
        .navigationTitle("Host Key Changed")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") {
                    if let connectionTest { connectionTest.cancel() } else { model.sheet = nil }
                }
            }
        }
        .confirmationDialog("Remove saved trust for \(endpoint.host)?", isPresented: $showReset, titleVisibility: .visible) {
            Button("Reset Saved Trust", role: .destructive) {
                Task {
                    // The same reset as from a connection's settings: a changed key is the case in
                    // which what was kept from the server before must not carry over.
                    if await model.resetTrust(endpoint: endpoint) {
                        if let connectionTest { connectionTest.resolvedPrompt() }
                        else { model.sheet = nil; model.sessionRevision += 1 }
                    } else { message = model.errorMessage; model.errorMessage = nil }
                }
            }
        } message: {
            Text("Only continue after independently verifying why the host key changed.")
        }
    }
}

enum BiometricUnlock {
    /// "Face ID" or "Touch ID" when biometrics can be used now, otherwise nil.
    static var name: String? { name(usableNow: true) }
    /// What this device has, even when it can't be used now, as when none is enrolled or it's locked out.
    static var deviceName: String? { name(usableNow: false) }
    private static func name(usableNow: Bool) -> String? {
        let context = LAContext()
        // `biometryType` is set by this call, whatever it answers.
        let usable = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        guard usable || !usableNow else { return nil }
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return nil
        }
    }
    static func symbol(for name: String) -> String { name == "Touch ID" ? "touchid" : "faceid" }
    /// What a Secure Enclave key that requires user presence accepts, as the start of a sentence.
    static var orPasscode: String { name.map { "\($0) or the device passcode" } ?? "The device passcode" }
}

extension View {
    func signInSheet(_ coordinator: SSHSignInCoordinator?, active: Bool = true) -> some View {
        sheet(item: Binding(get: { active ? coordinator?.request : nil }, set: { _ in })) { request in
            NavigationStack {
                if let coordinator { SSHSignInView(coordinator: coordinator, request: request).id(request.id) }
            }
            .interactiveDismissDisabled()
            .privacySensitive()
            .coversKeyboardCommands()
        }
    }
}

private struct SSHSignInView: View {
    let coordinator: SSHSignInCoordinator
    let request: SSHSignInPrompt
    @Environment(\.scenePhase) private var phase
    @State private var answers: [String]

    init(coordinator: SSHSignInCoordinator, request: SSHSignInPrompt) {
        self.coordinator = coordinator
        self.request = request
        _answers = State(initialValue: Array(repeating: "", count: request.fields.count))
    }

    var body: some View {
        Form {
            Section {
                if request.isJumpHost { Label("Jump Host", systemImage: "arrow.triangle.branch") }
                LabeledContent("Account", value: request.username)
                LabeledContent("Server", value: request.endpoint.displayName)
            } footer: {
                Text("Only enter account sign-in details here. Never enter an SSH private-key passphrase.")
            }
            if request.isPassword {
                Section {
                    SecureField("Account password", text: $answers[0])
                } footer: {
                    Text("Your account password is never saved. It stays in memory for this foreground session.")
                }
            } else {
                Section {
                    if !request.name.isEmpty { Text(verbatim: request.name).font(.headline) }
                    if !request.instruction.isEmpty { Text(verbatim: request.instruction) }
                    if request.fields.isEmpty {
                        ProgressView("Waiting for the server…")
                    }
                    ForEach(request.fields.indices, id: \.self) { index in
                        let field = request.fields[index]
                        let label = field.label.isEmpty ? "Response \(index + 1)" : field.label
                        VStack(alignment: .leading) {
                            Text(verbatim: label)
                            if field.echo {
                                TextField("Visible response", text: $answers[index])
                                    .accessibilityLabel(label + ", visible response")
                            } else {
                                SecureField("Private response", text: $answers[index]).accessibilityLabel(label)
                            }
                        }
                    }
                } header: { Text("Challenge from server") } footer: {
                    Text("The server supplies these instructions and chooses which responses are visible. Responses are never saved or reused.")
                }
                if !coordinator.earlierNotices.isEmpty {
                    Section("Earlier notices") {
                        ForEach(coordinator.earlierNotices) { round in
                            if !round.name.isEmpty { Text(verbatim: round.name).font(.headline) }
                            if !round.instruction.isEmpty { Text(verbatim: round.instruction) }
                        }
                    }
                }
            }
            if oversized { Text("Each response must fit in 2,048 UTF-8 bytes.").foregroundStyle(.red) }
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
        .navigationTitle(request.isPassword ? "Sign In to \(request.endpoint.host)" : "Interactive Sign-In (2FA)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { finish(nil) } }
            if !request.fields.isEmpty {
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.isPassword ? "Sign In" : "Continue") { finish(answers) }
                        .disabled(oversized || (request.isPassword && answers[0].isEmpty))
                }
            }
        }
        .onAppear { coordinator.noticeAppeared(request.id) }
        .onDisappear { finish(nil) }
        .onChange(of: phase) { _, phase in if phase == .background { finish(nil) } }
    }

    private var oversized: Bool { answers.contains { $0.utf8.count > 2048 } }
    private func finish(_ value: [String]?) {
        answers = Array(repeating: "", count: request.fields.count)
        coordinator.finish(request.id, answers: value)
    }
}

struct UnlockKeyView: View {
    let model: AppModel
    let identity: IdentityMetadata
    var connectionTest: ConnectionTest? = nil
    @Environment(\.scenePhase) private var scenePhase
    private var identities: IdentityStore { connectionTest?.identities ?? model.identities }
    @State private var passphrase = ""
    @State private var message: String?
    @State private var isWorking = false
    @State private var operation: Task<Void, Never>?
    @State private var completedUnlock = false
    @State private var biometryName = BiometricUnlock.name
    @State private var hasBiometricUnlock = false
    @State private var rememberWithBiometrics = false

    var body: some View {
        Form {
            if hasBiometricUnlock, let biometryName {
                Section {
                    Button(action: unlockWithBiometrics) {
                        Label("Unlock with \(biometryName)", systemImage: BiometricUnlock.symbol(for: biometryName))
                    }.disabled(isWorking)
                }
            }
            Section {
                SecureField("Private-key passphrase", text: $passphrase)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                    .onSubmit(unlock)
            } header: { Text(identity.name) } footer: {
                Text("The identity stays unlocked only for this foreground connection session. The passphrase is never saved.")
            }
            if connectionTest == nil, !hasBiometricUnlock, let biometryName, identity.requiresPassphrase {
                Section {
                    Toggle("Use \(biometryName) next time", isOn: $rememberWithBiometrics)
                } footer: {
                    Text("Keeps an unlocked copy of this key in this device's Keychain, readable only with \(biometryName) as enrolled now. The passphrase is still never saved. Turn it off in SSH Keys.")
                }
            }
            if let message { Section { Text(message).foregroundStyle(.red) } }
            Section {
                Button(action: unlock) {
                    HStack { Text("Unlock & Connect"); Spacer(); if isWorking { ProgressView() } }
                }.disabled(passphrase.isEmpty || isWorking)
            }
        }
        .navigationTitle("Unlock SSH Key")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancel() } } }
        .onDisappear { stopUnlock() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { cancel() } }
        .task {
            hasBiometricUnlock = await identities.hasBiometricUnlock(identity)
            if hasBiometricUnlock, biometryName != nil { unlockWithBiometrics() }
        }
    }

    private func unlock() {
        guard !isWorking, !passphrase.isEmpty else { return }
        isWorking = true; message = nil
        let remember = rememberWithBiometrics && !hasBiometricUnlock ? biometryName : nil
        operation = Task {
            do {
                if let connectionTest {
                    _ = try await identities.unlock(identity, passphrase: passphrase)
                    try Task.checkCancellation()
                    connectionTest.resolvedPrompt()
                } else {
                    try await model.unlockAndConnect(identity, passphrase: passphrase, rememberWith: remember)
                }
                completedUnlock = true; passphrase = ""
            } catch is CancellationError { passphrase = "" }
            catch { passphrase = ""; message = error.localizedDescription }
            isWorking = false
        }
    }

    private func unlockWithBiometrics() {
        guard !isWorking, let biometryName else { return }
        isWorking = true; message = nil
        operation = Task {
            do {
                _ = try await identities.unlockWithBiometrics(identity, reason: "Unlock “\(identity.name)” to connect.")
                try Task.checkCancellation()
                completedUnlock = true
                if let connectionTest { connectionTest.resolvedPrompt() }
                else { model.sheet = nil; model.sessionRevision += 1 }
            } catch is CancellationError {
            } catch IdentityError.biometricsDeclined {
                // Cancelled or not recognised: the passphrase field stays available.
            } catch IdentityError.biometricsUnavailable {
                hasBiometricUnlock = false
                message = "\(biometryName) unlock is no longer available for this key, for example because \(biometryName) changed. Enter its passphrase; you can turn \(biometryName) unlock on again below."
            } catch { message = error.localizedDescription }
            isWorking = false
        }
    }

    private func cancel() {
        stopUnlock()
        if let connectionTest { connectionTest.cancel() } else { model.sheet = nil }
    }

    private func stopUnlock() {
        passphrase = ""
        guard let operation, !completedUnlock else { return }
        operation.cancel(); self.operation = nil
        // Cancellation can race with caching the key, for example while enabling Face ID.
        if connectionTest == nil { Task { await model.cancelUnlock(identity) } }
    }
}

struct FingerprintView: View {
    let value: String
    var body: some View {
        Text(verbatim: value).font(.footnote.monospaced()).keyMaterialTypesetting().textSelection(.enabled)
            .accessibilityLabel("SHA-256 fingerprint, \(value)")
    }
}

struct PublicKeyText: View {
    let value: String
    var body: some View {
        Text(verbatim: value).font(.caption.monospaced()).keyMaterialTypesetting().textSelection(.enabled)
            .accessibilityLabel(Text(verbatim: value))
    }
}

extension Text {
    /// Key material is not language. iOS hyphenates English text that wraps inside a long token,
    /// drawing a "-" that is not part of the fingerprint or key. Typesetting it as "no linguistic
    /// content" (ISO 639-2 `zxx`) disables hyphenation, so lines break between any two characters
    /// without adding glyphs. The string, copied text and accessibility label are unchanged.
    func keyMaterialTypesetting() -> Text { typesettingLanguage(Locale.Language(identifier: "zxx")) }
}
#endif
