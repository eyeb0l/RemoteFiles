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
                    KeyExchangeRow(title: profile.jumpHost == nil ? "Server" : "Server, inside the tunnel", name: exchange.destination)
                    if let jump = exchange.jumpHost { KeyExchangeRow(title: "Jump host", name: jump) }
                } else if loaded {
                    Text("Not connected. Open a folder on this server to connect.").foregroundStyle(.secondary)
                }
            } header: { Text("Key exchange") } footer: {
                if let exchange { Text(explanation(exchange)) }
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
        let required = profile.requiresPostQuantumKeyExchange
            ? " This connection requires a post-quantum key exchange." : ""
        if exchange.isPostQuantum {
            return "Post-quantum: the keys come from a lattice-based exchange combined with X25519, so a recording of this connection can't be decrypted later without breaking both, even by a quantum computer." + required
        }
        return "Classical: this server\(profile.jumpHost == nil ? "" : " or its jump host") offers no post-quantum key exchange. Someone who records this connection could decrypt it if they later have a quantum computer large enough to break it. To refuse such servers, turn on Require Post-Quantum Key Exchange in this connection's Advanced settings."
    }
}

private struct KeyExchangeRow: View {
    let title: String
    let name: String
    private var postQuantum: Bool { KeyExchangeAlgorithm.isPostQuantum(name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title) {
                Label(postQuantum ? "Post-quantum" : "Classical", systemImage: postQuantum ? "lock.shield.fill" : "lock.open")
                    .foregroundStyle(postQuantum ? Color.green : Color.orange)
            }
            Text(KeyExchangeAlgorithm.displayName(name))
            Text(name).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
