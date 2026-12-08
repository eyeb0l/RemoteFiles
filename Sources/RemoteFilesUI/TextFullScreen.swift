#if os(iOS)
import SwiftUI

/// Whether the reader on screen has its text full screen, for the workspace around it to give the
/// reader the whole window.
struct ReaderFullScreenKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension View {
    /// Shows only the text: the navigation and bottom bars, the status bar and the home indicator go,
    /// and a few floating controls stay at the top corner, `actions` first and then Exit Full Screen,
    /// identified as `identifier`.
    func textFullScreen<Actions: View>(_ isOn: Binding<Bool>, identifier: String,
                                       @ViewBuilder actions: () -> Actions = { EmptyView() }) -> some View {
        modifier(TextFullScreen(isOn: isOn, identifier: identifier, actions: actions()))
    }
}

private struct TextFullScreen<Actions: View>: ViewModifier {
    @Binding var isOn: Bool
    let identifier: String
    let actions: Actions
    /// The window's own top inset, outside anything this adds.
    @State private var topInset: CGFloat = 0
    /// A phone's camera housing keeps a band at the top that the hidden status bar no longer uses.
    /// The controls go there, beside the housing; elsewhere they get a row of their own above the
    /// text. Neither covers the text.
    private var inBand: Bool { topInset >= 50 }
    func body(content: Content) -> some View {
        content
            .safeAreaBar(edge: .top, spacing: 0) {
                if isOn, !inBand {
                    controls.frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isOn, inBand {
                    // Far enough in from the side to clear the rounded corner of the screen.
                    controls.frame(height: topInset).padding(.trailing, 28)
                        .ignoresSafeArea(edges: .top)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
            .toolbarVisibility(isOn ? .hidden : .automatic, for: .navigationBar, .bottomBar)
            .statusBarHidden(isOn)
            .persistentSystemOverlays(isOn ? .hidden : .automatic)
    }
    private var controls: some View {
        GlassEffectContainer {
            HStack(spacing: 8) {
                actions
                Button { withAnimation { isOn = false } } label: {
                    Label("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .accessibilityIdentifier(identifier)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
        }
        .transition(.opacity)
    }
}

/// Full screen in the editor, for the View menu's Enter and Exit Full Screen (⌃⌘F). The editor covers
/// the reader, whose commands the menu otherwise follows.
struct FullScreenCommand: Equatable {
    var isOn: Bool
    var toggle: () -> Void
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.isOn == rhs.isOn }
}

/// Enter Full Screen, for a toolbar.
struct EnterFullScreenButton: View {
    @Binding var isOn: Bool
    var body: some View {
        Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { withAnimation { isOn = true } }
    }
}
#endif
