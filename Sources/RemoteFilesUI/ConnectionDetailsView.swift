#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// How an open connection is secured: the key exchange agreed with the server, and with its jump host.
struct ConnectionDetailsView: View {
    let model: AppModel
    let profile: ConnectionProfile
    let edit: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var exchange: ConnectionKeyExchange?
    @State private var loaded = false

    var body: some View {
        Form {
            if !model.demo, let exchange {
                Section { KeyExchangeSummary(postQuantum: exchange.isPostQuantum, explanation: explanation(exchange)) }
            }
            if !model.demo {
                Button("Edit Connection", systemImage: "pencil") { edit(); dismiss() }
            }
            Section("Server") {
                LabeledContent("Address", value: "\(profile.host):\(String(profile.port))")
                LabeledContent("Account", value: profile.username)
                if let jump = profile.jumpHost {
                    LabeledContent("Jump host", value: "\(jump.username)@\(jump.host):\(String(jump.port))")
                }
            }
            Section {
                if model.demo {
                    Text("Demo has no server connection.").foregroundStyle(.secondary)
                } else if let exchange {
                    if let jump = exchange.jumpHost {
                        KeyExchangeRow(name: exchange.destination, hop: "Server")
                        KeyExchangeRow(name: jump, hop: "Jump host")
                    } else {
                        KeyExchangeRow(name: exchange.destination, hop: nil)
                    }
                } else if loaded {
                    Text("Not connected. Open a folder on this server to connect.").foregroundStyle(.secondary)
                }
            } header: { Text("Key exchange") } footer: {
                if !model.demo, let exchange, let note = footnote(exchange) { Text(note) }
            }
        }
        .navigationTitle(profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .task {
            exchange = await model.keyExchange(of: profile.id)
            loaded = true
        }
    }

    private func explanation(_ exchange: ConnectionKeyExchange) -> String {
        if exchange.isPostQuantum {
            return "The keys come from a lattice-based exchange combined with X25519, so a recording of this connection can't be decrypted later without breaking both, even by a quantum computer."
        }
        if KeyExchangeAlgorithm.isPostQuantum(exchange.destination) {
            // Only the jump hop is classical: the server's own session inside the tunnel keeps its post-quantum exchange.
            return "The jump host offers no post-quantum key exchange, so a recording of the tunnel through it could be decrypted later by a large enough quantum computer. The server's own exchange inside the tunnel is post-quantum, so what you open on the server stays protected."
        }
        return "This server offers no post-quantum key exchange. Someone who records this connection could decrypt it if they later have a quantum computer large enough to break it."
    }

    private func footnote(_ exchange: ConnectionKeyExchange) -> String? {
        if profile.requiresPostQuantumKeyExchange { return "This connection requires a post-quantum key exchange." }
        if exchange.isPostQuantum { return nil }
        return "To refuse such servers, turn on Require Post-Quantum Key Exchange in this connection's Advanced settings."
    }
}

private extension KeyExchangeAlgorithm {
    static func statusName(postQuantum: Bool) -> String { postQuantum ? "Post-quantum" : "Classical" }
    static func statusSymbol(postQuantum: Bool) -> String { postQuantum ? "lock.shield.fill" : "lock.open.fill" }
    static func statusTint(postQuantum: Bool) -> Color { postQuantum ? .green : .orange }
}

/// The connection's verdict, with what it means, at the top of the sheet.
private struct KeyExchangeSummary: View {
    let postQuantum: Bool
    let explanation: String
    @ScaledMetric(relativeTo: .title2) private var iconWidth = 30
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // At accessibility sizes the icon goes above the text, which then has the row's whole width.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 14))
        layout {
            Image(systemName: KeyExchangeAlgorithm.statusSymbol(postQuantum: postQuantum))
                .font(.title2)
                .foregroundStyle(KeyExchangeAlgorithm.statusTint(postQuantum: postQuantum))
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : iconWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(KeyExchangeAlgorithm.statusName(postQuantum: postQuantum)).font(.headline)
                Text(explanation).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// One hop's agreed algorithm, by its readable and its SSH name. Behind a jump host each row also names its hop
/// and says whether that hop is post-quantum, because the two hops can differ.
private struct KeyExchangeRow: View {
    let name: String
    let hop: String?
    @ScaledMetric private var iconWidth = 24
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var postQuantum: Bool { KeyExchangeAlgorithm.isPostQuantum(name) }
    private var readable: String { KeyExchangeAlgorithm.displayName(name) }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                // The hop goes above the names, which then have the row's whole width.
                VStack(alignment: .leading, spacing: 4) {
                    if let hop {
                        HStack(alignment: .firstTextBaseline) { status; Text(hop).foregroundStyle(.secondary) }
                        statusName
                    }
                    names
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    if hop != nil { status.frame(width: iconWidth) }
                    names
                    if let hop {
                        Spacer(minLength: 12)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(hop).foregroundStyle(.secondary)
                            statusName
                        }
                        .fixedSize()
                    }
                }
            }
        }
        // VoiceOver reads the hop first, wherever it is shown.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([hop, readable].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue([hop.map { _ in KeyExchangeAlgorithm.statusName(postQuantum: postQuantum) }, readable == name ? nil : name]
            .compactMap { $0 }.joined(separator: ", "))
    }

    private var status: some View {
        Image(systemName: KeyExchangeAlgorithm.statusSymbol(postQuantum: postQuantum))
            .foregroundStyle(KeyExchangeAlgorithm.statusTint(postQuantum: postQuantum))
    }

    private var statusName: some View {
        Text(KeyExchangeAlgorithm.statusName(postQuantum: postQuantum))
            .font(.footnote)
            .foregroundStyle(KeyExchangeAlgorithm.statusTint(postQuantum: postQuantum))
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(readable)
            if readable != name {
                Text(name).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}
#endif
