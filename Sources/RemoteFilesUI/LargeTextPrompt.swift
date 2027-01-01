#if os(iOS)
import SwiftUI

struct PromptAnswer: Identifiable {
    let title: String
    var role: ButtonRole?
    var action: () -> Void = {}
    var id: String { title }
}

extension View {
    /// An alert, or a dialog beside what was tapped. At accessibility text sizes either can push its answers off
    /// a small screen, so a sheet takes its place.
    func prompt<Item: Identifiable>(_ item: Binding<Item?>, asDialog: Bool = false, title: @escaping (Item) -> String,
                                    message: @escaping (Item) -> String, answers: @escaping (Item) -> [PromptAnswer]) -> some View {
        modifier(LargeTextPrompt(item: item, asDialog: asDialog, title: title, message: message, answers: answers))
    }
}

private struct LargeTextPrompt<Item: Identifiable>: ViewModifier {
    @Binding var item: Item?
    let asDialog: Bool
    let title: (Item) -> String
    let message: (Item) -> String
    let answers: (Item) -> [PromptAnswer]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// An answer can present something of its own, once the sheet has left the screen.
    @State private var chosen: (() -> Void)?
    /// How the open prompt began. It stays that way if the text size changes, because an alert clears the
    /// question as it goes, which would leave a sheet that took its place with none.
    @State private var opened: Bool?

    func body(content: Content) -> some View {
        let large = opened ?? dynamicTypeSize.isAccessibilitySize
        let heading = item.map(title) ?? ""
        content
            .onChange(of: item?.id, initial: true) { _, id in
                opened = id == nil ? nil : opened ?? dynamicTypeSize.isAccessibilitySize
            }
            .alert(heading, item: shown(!large && !asDialog)) { buttons($0) } message: { Text(message($0)) }
            .confirmationDialog(heading, item: shown(!large && asDialog), titleVisibility: .visible) { buttons($0) } message: { Text(message($0)) }
            .sheet(item: shown(large), onDismiss: {
                let action = chosen
                chosen = nil
                action?()
            }) { current in
                PromptQuestion(title: title(current), message: message(current), answers: answers(current)) { answer in
                    // The sheet can take another tap while it closes. The first answer stands.
                    guard item != nil else { return }
                    chosen = answer.action
                    item = nil
                }
                .coversKeyboardCommands()
            }
    }

    private func shown(_ enabled: Bool) -> Binding<Item?> {
        Binding(get: { enabled ? item : nil }, set: { if enabled { item = $0 } })
    }

    private func buttons(_ current: Item) -> some View {
        ForEach(answers(current)) { Button($0.title, role: $0.role, action: $0.action) }
    }
}

struct PromptQuestion: View {
    let title: String
    let message: String
    let answers: [PromptAnswer]
    let choose: (PromptAnswer) -> Void

    var body: some View {
        // The question alone scrolls, unless the answers would leave it no room.
        ViewThatFits(in: .vertical) {
            VStack(spacing: 8) {
                ScrollView { question }.frame(minHeight: 120, idealHeight: 120, maxHeight: .infinity)
                Divider()
                choices
            }
            ScrollView {
                VStack(spacing: 8) { question; Divider(); choices }
            }
        }
        .padding()
    }

    private var question: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(message)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var choices: some View {
        ForEach(answers) { answer in
            Button(role: answer.role) { choose(answer) } label: {
                Text(answer.title).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }
            .keyboardShortcut(answer.role == .cancel ? .cancelAction : nil)
        }
    }
}
#endif
