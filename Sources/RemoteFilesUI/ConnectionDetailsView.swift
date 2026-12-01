#if os(iOS)
import SwiftUI
import RemoteFilesCore

/// How an open connection is secured: the key exchange agreed with the server, and with its jump host.
struct ConnectionDetailsView: View {
    let model: AppModel
    let profile: ConnectionProfile
    @Environment(\.dismiss) private var dismiss
    @State private var exchange: ConnectionKeyExchange?
    @State private var loaded = false

    var body: some View {
        Form {
            if !model.demo, let exchange {
                Section { KeyExchangeSummary(postQuantum: exchange.isPostQuantum, explanation: explanation(exchange)) }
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
                    let hops = exchange.jumpHost != nil
                    KeyExchangeRow(title: hops ? "Server, inside the tunnel" : "Algorithm", name: exchange.destination, showsStatus: hops)
                    if let jump = exchange.jumpHost { KeyExchangeRow(title: "Jump host", name: jump, showsStatus: true) }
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
        return "This server\(profile.jumpHost == nil ? "" : " or its jump host") offers no post-quantum key exchange. Someone who records this connection could decrypt it if they later have a quantum computer large enough to break it."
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

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: KeyExchangeAlgorithm.statusSymbol(postQuantum: postQuantum))
                .font(.title2)
                .foregroundStyle(KeyExchangeAlgorithm.statusTint(postQuantum: postQuantum))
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

/// One hop's agreed algorithm, by its readable and its SSH name. With a jump host each hop also shows whether it
/// is post-quantum, because the two can differ.
private struct KeyExchangeRow: View {
    let title: String
    let name: String
    let showsStatus: Bool
    private var postQuantum: Bool { KeyExchangeAlgorithm.isPostQuantum(name) }
    private var readable: String { KeyExchangeAlgorithm.displayName(name) }

    var body: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                Text(readable).foregroundStyle(.primary)
                if readable != name {
                    Text(name).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .multilineTextAlignment(.trailing)
        } label: {
            if showsStatus {
                Label {
                    Text(title)
                } icon: {
                    Image(systemName: KeyExchangeAlgorithm.statusSymbol(postQuantum: postQuantum))
                        .foregroundStyle(KeyExchangeAlgorithm.statusTint(postQuantum: postQuantum))
                        .accessibilityLabel(KeyExchangeAlgorithm.statusName(postQuantum: postQuantum))
                }
            } else {
                Text(title)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
